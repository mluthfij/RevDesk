using System.Buffers.Binary;

namespace TabMon.Core;

[Flags]
public enum VideoFlags : byte
{
    None = 0,
    Keyframe = 1 << 0,
    EndOfFrame = 1 << 1,
}

/// <summary>Prefix of a TCP_VIDEO_FRAME payload; the Annex-B frame follows it.</summary>
public readonly record struct TcpVideoFrameHeader(uint FrameSeq, VideoFlags Flags, ulong PtsUs)
{
    public const int Size = 13;

    public byte[] Encode()
    {
        var bytes = new byte[Size];
        Write(bytes);
        return bytes;
    }

    public void Write(Span<byte> destination)
    {
        BinaryPrimitives.WriteUInt32BigEndian(destination, FrameSeq);
        destination[4] = (byte)Flags;
        BinaryPrimitives.WriteUInt64BigEndian(destination[5..], PtsUs);
    }

    public static (TcpVideoFrameHeader Header, byte[] Frame) Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var header = new TcpVideoFrameHeader(r.U32(), (VideoFlags)r.U8(), r.U64());
        return (header, r.Rest());
    }

    /// <summary>One whole TCP_VIDEO_FRAME control message (8-byte frame header + 13-byte video header + frame).</summary>
    public static byte[] EncodeControlFrame(uint frameSeq, bool isKeyframe, ulong ptsUs, ReadOnlySpan<byte> frame)
    {
        var payloadLength = Size + frame.Length;
        var bytes = new byte[ProtocolConstants.TcpHeaderSize + payloadLength];
        ControlFrame.WriteHeader(bytes, ControlMessageType.TcpVideoFrame, payloadLength);
        var flags = isKeyframe ? VideoFlags.Keyframe | VideoFlags.EndOfFrame : VideoFlags.EndOfFrame;
        new TcpVideoFrameHeader(frameSeq, flags, ptsUs).Write(bytes.AsSpan(ProtocolConstants.TcpHeaderSize));
        frame.CopyTo(bytes.AsSpan(ProtocolConstants.TcpHeaderSize + Size));
        return bytes;
    }
}

/// <summary>28-byte header: magic "TV", version, flags, sessionId, frameSeq, fragIdx, fragCount, ptsUs.</summary>
public readonly record struct UdpVideoHeader(VideoFlags Flags, ulong SessionId, uint FrameSeq, ushort FragIdx, ushort FragCount, ulong PtsUs)
{
    public void Write(Span<byte> d)
    {
        ProtocolConstants.UdpMagic.CopyTo(d);
        d[2] = ProtocolConstants.Version;
        d[3] = (byte)Flags;
        BinaryPrimitives.WriteUInt64BigEndian(d[4..], SessionId);
        BinaryPrimitives.WriteUInt32BigEndian(d[12..], FrameSeq);
        BinaryPrimitives.WriteUInt16BigEndian(d[16..], FragIdx);
        BinaryPrimitives.WriteUInt16BigEndian(d[18..], FragCount);
        BinaryPrimitives.WriteUInt64BigEndian(d[20..], PtsUs);
    }

    /// <summary>
    /// Null for anything malformed: wrong magic/version, fragCount 0 or above the limit, fragIdx out of
    /// range, or a datagram larger than the protocol allows.
    /// </summary>
    public static UdpVideoHeader? Decode(ReadOnlySpan<byte> datagram)
    {
        if (datagram.Length < ProtocolConstants.UdpHeaderSize || datagram.Length > ProtocolConstants.MaxUdpDatagram) return null;
        var magic = ProtocolConstants.UdpMagic;
        if (datagram[0] != magic[0] || datagram[1] != magic[1] || datagram[2] != ProtocolConstants.Version) return null;
        var header = new UdpVideoHeader(
            (VideoFlags)datagram[3],
            BinaryPrimitives.ReadUInt64BigEndian(datagram[4..]),
            BinaryPrimitives.ReadUInt32BigEndian(datagram[12..]),
            BinaryPrimitives.ReadUInt16BigEndian(datagram[16..]),
            BinaryPrimitives.ReadUInt16BigEndian(datagram[18..]),
            BinaryPrimitives.ReadUInt64BigEndian(datagram[20..]));
        if (header.FragCount == 0 || header.FragCount > ProtocolConstants.MaxFragments || header.FragIdx >= header.FragCount) return null;
        return header;
    }
}

public static class PacketFragmenter
{
    /// <summary>
    /// Splits one Annex-B frame into datagrams of at most 1200 bytes. Every fragment except the last
    /// carries exactly MaxUdpPayload bytes, which lets the client place fragments by index into a
    /// pre-allocated buffer. Returns [] for empty frames or frames above MaxFrameBytes.
    /// </summary>
    public static List<byte[]> Fragment(ReadOnlySpan<byte> frameData, ulong sessionId, uint frameSeq, ulong ptsUs, bool isKeyframe)
    {
        const int chunk = ProtocolConstants.MaxUdpPayload;
        if (frameData.IsEmpty || frameData.Length > ProtocolConstants.MaxFrameBytes) return [];
        var count = (frameData.Length + chunk - 1) / chunk;
        var packets = new List<byte[]>(count);
        var offset = 0;
        for (var index = 0; index < count; index++)
        {
            var length = Math.Min(chunk, frameData.Length - offset);
            var flags = isKeyframe ? VideoFlags.Keyframe : VideoFlags.None;
            if (index == count - 1) flags |= VideoFlags.EndOfFrame;
            var packet = new byte[ProtocolConstants.UdpHeaderSize + length];
            new UdpVideoHeader(flags, sessionId, frameSeq, (ushort)index, (ushort)count, ptsUs).Write(packet);
            frameData.Slice(offset, length).CopyTo(packet.AsSpan(ProtocolConstants.UdpHeaderSize));
            packets.Add(packet);
            offset += length;
        }
        return packets;
    }
}

/// <summary>
/// Paces TCP video by what the tablet has received (videoAck), not by what the host's socket accepted.
/// A socket reports a send done once bytes sit in a local buffer (the kernel's, or cloudflared's).
/// Counting only acknowledged frames keeps the queue to about one round trip; when the link slows
/// down, the host encodes fewer frames instead of queueing them.
/// </summary>
public sealed class VideoPacer
{
    /// <summary>No new frame is encoded while this much video is unacknowledged.</summary>
    public const int SoftCapBytes = 192 * 1_024;
    /// <summary>An already encoded frame is dropped (costing a keyframe) only past this much.</summary>
    public const int HardCapBytes = 1_024 * 1_024;
    public const ulong QueueSlackNs = 100_000_000;
    public const ulong MinQueueAgeNs = 150_000_000;
    public const ulong DefaultQueueAgeNs = 300_000_000;
    internal const ulong RttWindowNs = 10_000_000_000;

    private readonly record struct Sent(uint Seq, int Bytes, ulong SentNs);

    private readonly LinkedList<Sent> _sent = new(); // oldest first
    private ulong? _rttCurrent;
    private ulong? _rttPrevious;
    private ulong? _windowStartNs;

    public int UnackedBytes { get; private set; }

    public int UnackedFrames => _sent.Count;

    public ulong? MinRttNs => (_rttCurrent, _rttPrevious) switch
    {
        ({ } current, { } previous) => Math.Min(current, previous),
        var (current, previous) => current ?? previous,
    };

    public ulong MaxQueueAgeNs => MinRttNs is { } rtt ? Math.Max(MinQueueAgeNs, rtt + QueueSlackNs) : DefaultQueueAgeNs;

    /// <summary>Whether to encode a new frame now.</summary>
    public bool HasRoom(ulong nowNs)
    {
        if (_sent.First is not { } oldest) return true;
        var age = nowNs >= oldest.Value.SentNs ? nowNs - oldest.Value.SentNs : 0;
        return UnackedBytes < SoftCapBytes && age < MaxQueueAgeNs;
    }

    /// <summary>Whether an already encoded frame may still go out (only a stuck pipe refuses it).</summary>
    public bool Accepts(int bytes) => _sent.Count == 0 || UnackedBytes + bytes <= HardCapBytes;

    public void NoteSent(uint seq, int bytes, ulong nowNs)
    {
        _sent.AddLast(new Sent(seq, bytes, nowNs));
        UnackedBytes += bytes;
    }

    /// <summary>Frees every frame up to and including seq. Returns whether anything was freed.</summary>
    public bool Ack(uint seq, ulong nowNs)
    {
        Sent? acked = null;
        while (_sent.First is { } first && unchecked((int)(seq - first.Value.Seq)) >= 0)
        {
            _sent.RemoveFirst();
            UnackedBytes -= first.Value.Bytes;
            acked = first.Value;
        }
        if (acked is not { } frame) return false;
        NoteRtt(nowNs >= frame.SentNs ? nowNs - frame.SentNs : 0, nowNs);
        return true;
    }

    private void NoteRtt(ulong rtt, ulong nowNs)
    {
        if (_windowStartNs is { } start && unchecked(nowNs - start) < RttWindowNs)
        {
            _rttCurrent = Math.Min(_rttCurrent ?? rtt, rtt);
            return;
        }
        _rttPrevious = _rttCurrent;
        _rttCurrent = rtt;
        _windowStartNs = nowNs;
    }
}

/// <summary>Lets at most one forced keyframe through per minIntervalNs (150 ms by default).</summary>
public sealed class IdrThrottle(ulong minIntervalNs = ProtocolConstants.MinIdrIntervalNs)
{
    private ulong? _lastAllowedNs;

    public ulong MinIntervalNs { get; } = minIntervalNs;

    public bool ShouldAllow(ulong nowNs)
    {
        if (_lastAllowedNs is { } last && nowNs >= last && nowNs - last < MinIntervalNs) return false;
        _lastAllowedNs = nowNs;
        return true;
    }

    public void Reset() => _lastAllowedNs = null;
}

/// <summary>Monotonic nanoseconds (like DispatchTime.uptimeNanoseconds on the Mac host).</summary>
public static class MonotonicClock
{
    private static readonly ulong Frequency = (ulong)System.Diagnostics.Stopwatch.Frequency;

    public static ulong NowNs => (ulong)((UInt128)(ulong)System.Diagnostics.Stopwatch.GetTimestamp() * 1_000_000_000UL / Frequency);

    public static ulong NowMs => NowNs / 1_000_000;
}
