using System.Buffers.Binary;

namespace TabMon.Core;

// Wire protocol v1 shared with the Android client (android-app/.../Protocol.java) and the Mac host
// (mac-host/Sources/TabMonCore/Protocol.swift). All multi-byte integers are big-endian. Keep every
// implementation byte-for-byte in sync: testdata/protocol/golden-vectors.json checks it.

public static class ProtocolConstants
{
    public static ReadOnlySpan<byte> TcpMagic => "TM"u8;
    public static ReadOnlySpan<byte> UdpMagic => "TV"u8;
    public const byte Version = 0x01;

    public const int TcpHeaderSize = 8;
    /// <summary>Upper bound for every control message except TCP_VIDEO_FRAME and CAMERA_FRAME.</summary>
    public const int MaxTcpPayload = 65_536;

    public const int UdpHeaderSize = 28;
    /// <summary>Whole datagram, kept below the 1500-byte Wi-Fi MTU so IP never fragments.</summary>
    public const int MaxUdpDatagram = 1_200;
    public const int MaxUdpPayload = MaxUdpDatagram - UdpHeaderSize; // 1_172
    public const int MaxFragments = 1_024;
    /// <summary>Largest encoded frame the host ships; the Android reassembly buffer is pre-allocated to this.</summary>
    public const int MaxFrameBytes = MaxFragments * MaxUdpPayload; // 1_200_128
    /// <summary>TCP fallback carries whole frames, so its bound is the frame bound plus the 13-byte header.</summary>
    public const int MaxTcpVideoPayload = TcpVideoFrameHeader.Size + MaxFrameBytes;

    public const ushort DefaultPort = 47_910;
    public const string ServiceType = "_revdesk._tcp";
    public const ulong MinIdrIntervalNs = 150_000_000;
    public static ReadOnlySpan<byte> AuthMessageSuffix => "revdesk-v1"u8;

    public static readonly IReadOnlySet<int> ValidFps = new HashSet<int> { 15, 30, 60 };
    public const int MinBitrateKbps = 500;
    public const int MaxBitrateKbps = 6_000;
    public const int MinWidth = 320;
    public const int MaxWidth = 2_560;
    public const int MinHeight = 240;
    public const int MaxHeight = 1_600;
    public const int DefaultWidth = 1_280;
    public const int DefaultHeight = 800;
    public const int DefaultFps = 60;
    public const int DefaultBitrateKbps = 2_500;

    public static bool IsValidBitrate(int kbps) => kbps is >= MinBitrateKbps and <= MaxBitrateKbps;
}

public enum ControlMessageType : byte
{
    Hello = 0x01,
    Challenge = 0x02,
    AuthProof = 0x03,
    AuthOk = 0x04,
    AuthFail = 0x05,
    VideoConfig = 0x06,
    RequestIdr = 0x07,
    UpdateParams = 0x08,
    Ping = 0x09,
    Pong = 0x0A,
    TcpVideoFrame = 0x0B,
    Disconnect = 0x0C,
    /// <summary>Touch input, tablet → host. Only sent after AUTH_OK reported touch as usable.</summary>
    InputPointer = 0x0D,
    InputScroll = 0x0E,
    /// <summary>Host → tablet: the touch input state changed (only to tablets that declared touch input).</summary>
    InputStatus = 0x0F,
    /// <summary>Three-finger swipe gesture, tablet → host.</summary>
    InputSwipe = 0x10,
    /// <summary>Relative cursor motion (trackpad mode), tablet → host.</summary>
    InputMoveRel = 0x11,
    /// <summary>Staged UTF-8 text typed on the tablet's virtual keyboard bar, tablet → host.</summary>
    InputText = 0x12,
    /// <summary>Special key press (Return / Backspace / Tab / Escape), tablet → host.</summary>
    InputKey = 0x13,
    /// <summary>Host → tablet: a text input gained focus after a tablet click, open the keyboard bar.</summary>
    ShowKeyboard = 0x14,
    /// <summary>Audio streaming toggle, tablet → host (1 byte: 0 = off, 1 = on).</summary>
    SetAudio = 0x15,
    /// <summary>Self-contained IMA-ADPCM audio frame for TCP fallback, host → tablet.</summary>
    TcpAudioFrame = 0x16,
    /// <summary>Host → tablet: audio streaming state changed (1 byte: AudioState).</summary>
    AudioStatus = 0x17,
    /// <summary>Lock or unlock the host's own keyboard and mouse, tablet → host.</summary>
    SetInputLock = 0x18,
    /// <summary>Host → tablet: local input lock state changed (only to tablets declaring CAP_INPUT_LOCK).</summary>
    InputLockStatus = 0x19,
    /// <summary>Three-finger swipe that follows the fingers, tablet → host (after inputFeatures.swipeTracking).</summary>
    InputSwipeTrack = 0x1A,
    /// <summary>Host → tablet: what this host understands beyond v1 touch input.</summary>
    InputFeatures = 0x1B,
    /// <summary>A physical key on the tablet, already a macOS virtual key code (after inputFeatures.hardwareKeyboard).</summary>
    InputHardwareKey = 0x1C,
    /// <summary>Raw relative motion, buttons and wheel of a physical mouse on the tablet.</summary>
    InputMouseRel = 0x1D,
    /// <summary>Host → tablet: start (1) or stop (0) sending the tablet's microphone.</summary>
    MicRequest = 0x1E,
    /// <summary>Tablet → host: one mono IMA-ADPCM microphone frame.</summary>
    MicFrame = 0x1F,
    /// <summary>Tablet → host: microphone state.</summary>
    MicStatus = 0x20,
    /// <summary>Tablet → host: the TCP video frame with this sequence number reached the decoder.</summary>
    VideoAck = 0x21,
    /// <summary>Host → tablet: start or stop the tablet's camera.</summary>
    CameraRequest = 0x22,
    /// <summary>Tablet → host: one H.264 access unit from the camera.</summary>
    CameraFrame = 0x23,
    /// <summary>Tablet → host: camera state.</summary>
    CameraStatus = 0x24,
    /// <summary>Host → tablet: whether file access and the terminal are allowed now.</summary>
    RemoteStatus = 0x25,
    /// <summary>Tablet → host: one file operation.</summary>
    FileRequest = 0x26,
    /// <summary>Host → tablet: the answer to a fileRequest, or a later event of it.</summary>
    FileResponse = 0x27,
    /// <summary>Either way: one piece of a download or upload.</summary>
    FileChunk = 0x28,
    /// <summary>Either way: how many bytes of a transfer the receiver has stored.</summary>
    FileAck = 0x29,
    /// <summary>Either way: terminal bytes.</summary>
    TerminalData = 0x2A,
    /// <summary>Either way: open / resize / close a terminal, or the host's opened / exited.</summary>
    TerminalControl = 0x2B,
    /// <summary>Tablet → host: stop or resume the video while the tablet does not show it.</summary>
    SetVideoPaused = 0x2C,
    /// <summary>Host → tablet: whether the host takes the tablet's clipboard now.</summary>
    ClipboardStatus = 0x2D,
    /// <summary>Tablet → host: what the tablet copied, for the host's clipboard.</summary>
    ClipboardData = 0x2E,
}

/// <summary>Optional trailing HELLO byte: what the tablet can do besides showing video.</summary>
[Flags]
public enum ClientCapabilities : byte
{
    None = 0,
    TouchInput = 1 << 0,
    Audio = 1 << 1,
    /// <summary>The tablet can remember this host and authenticate later with a device key.</summary>
    Pairing = 1 << 2,
    InputLock = 1 << 3,
    SwipeTracking = 1 << 4,
    HardwareKeyboard = 1 << 5,
    MouseRelative = 1 << 6,
    Microphone = 1 << 7,
}

/// <summary>Second optional HELLO byte; it follows the HelloIdentity.</summary>
[Flags]
public enum ClientCapabilitiesExt : byte
{
    None = 0,
    Camera = 1 << 0,
    RemoteAccess = 1 << 1,
    Clipboard = 1 << 2,
}

/// <summary>Host → tablet bit mask (inputFeatures).</summary>
[Flags]
public enum HostInputFeatures : byte
{
    None = 0,
    SwipeTracking = 1 << 0,
    HardwareKeyboard = 1 << 1,
    MouseRelative = 1 << 2,
    /// <summary>The host paces TCP video by videoAck, so the tablet should send one per TCP video frame.</summary>
    VideoAck = 1 << 3,
    /// <summary>The host runs on Windows, so the tablet adapts shortcut labels and Ctrl-based shortcuts without affecting macOS.</summary>
    WindowsHost = 1 << 4,
}

public enum InputLockState : byte
{
    Unavailable = 0,
    Unlocked = 1,
    Locked = 2,
    LockedKeyboardOpen = 3,
}

public enum InputLockReason : byte
{
    None = 0,
    Tablet = 1,
    MacShortcut = 2,
    MacClicks = 3,
    MenuBar = 4,
    TapFailed = 5,
    InputUnavailable = 6,
    TimeLimit = 7,
}

/// <summary>Whether the host can capture and send system audio.</summary>
public enum AudioState : byte
{
    Unavailable = 0,
    Off = 1,
    Active = 2,
}

/// <summary>Whether touches on the tablet drive the host's pointer.</summary>
public enum InputState : byte
{
    Unavailable = 0,
    NeedsPermission = 1,
    Active = 2,
    /// <summary>--test-pattern: touches are logged by the host, never injected.</summary>
    DryRun = 3,
}

public enum TransportMode : byte
{
    Udp = 0,
    Tcp = 1,
}

public enum AuthFailReason : byte
{
    BadPin = 1,
    BadVersion = 2,
    Busy = 3,
    RateLimited = 4,
}

public static class WireEnums
{
    public static InputLockState ToInputLockState(byte raw) => raw <= 3 ? (InputLockState)raw : InputLockState.Unavailable;
    public static InputLockReason ToInputLockReason(byte raw) => raw <= 7 ? (InputLockReason)raw : InputLockReason.None;
    public static AudioState ToAudioState(byte raw) => raw <= 2 ? (AudioState)raw : AudioState.Unavailable;
    /// <summary>Unknown future values read as unavailable rather than failing the session.</summary>
    public static InputState ToInputState(byte raw) => raw <= 3 ? (InputState)raw : InputState.Unavailable;
    public static bool AcceptsInput(this InputState state) => state is InputState.Active or InputState.DryRun;
    public static bool IsLocked(this InputLockState state) => state is InputLockState.Locked or InputLockState.LockedKeyboardOpen;
    public static bool IsDefined(ControlMessageType type) => (byte)type is >= 0x01 and <= 0x2E;
}

public enum ProtocolErrorKind
{
    InvalidMagic,
    UnsupportedVersion,
    UnknownMessageType,
    PayloadTooLarge,
    Truncated,
    InvalidValue,
}

public sealed class ProtocolException(ProtocolErrorKind kind, string detail = "") : Exception($"{kind}{(detail.Length > 0 ? ": " + detail : "")}")
{
    public ProtocolErrorKind Kind { get; } = kind;
    public string Detail { get; } = detail;

    public static ProtocolException Invalid(string detail) => new(ProtocolErrorKind.InvalidValue, detail);
}

// MARK: - Big-endian byte helpers

/// <summary>Growable big-endian writer for control payloads (small messages; video uses spans directly).</summary>
public sealed class ByteWriter(int capacity = 16)
{
    private byte[] _buffer = new byte[Math.Max(capacity, 1)];

    public int Length { get; private set; }

    private Span<byte> Grow(int count)
    {
        if (Length + count > _buffer.Length)
        {
            Array.Resize(ref _buffer, Math.Max(_buffer.Length * 2, Length + count));
        }
        var span = _buffer.AsSpan(Length, count);
        Length += count;
        return span;
    }

    public ByteWriter U8(byte value)
    {
        Grow(1)[0] = value;
        return this;
    }

    public ByteWriter U16(ushort value)
    {
        BinaryPrimitives.WriteUInt16BigEndian(Grow(2), value);
        return this;
    }

    public ByteWriter U32(uint value)
    {
        BinaryPrimitives.WriteUInt32BigEndian(Grow(4), value);
        return this;
    }

    public ByteWriter U64(ulong value)
    {
        BinaryPrimitives.WriteUInt64BigEndian(Grow(8), value);
        return this;
    }

    public ByteWriter I16(short value) => U16(unchecked((ushort)value));

    public ByteWriter I32(int value) => U32(unchecked((uint)value));

    public ByteWriter Bytes(ReadOnlySpan<byte> bytes)
    {
        bytes.CopyTo(Grow(bytes.Length));
        return this;
    }

    public byte[] ToArray() => _buffer.AsSpan(0, Length).ToArray();
}

/// <summary>Big-endian reader that throws <see cref="ProtocolErrorKind.Truncated"/> past the end.</summary>
public ref struct ByteReader(ReadOnlySpan<byte> data)
{
    private readonly ReadOnlySpan<byte> _data = data;
    private int _position;

    public readonly int Remaining => _data.Length - _position;

    private ReadOnlySpan<byte> Take(int count)
    {
        if (count < 0 || Remaining < count) throw new ProtocolException(ProtocolErrorKind.Truncated);
        var slice = _data.Slice(_position, count);
        _position += count;
        return slice;
    }

    public byte U8() => Take(1)[0];

    public ushort U16() => BinaryPrimitives.ReadUInt16BigEndian(Take(2));

    public uint U32() => BinaryPrimitives.ReadUInt32BigEndian(Take(4));

    public ulong U64() => BinaryPrimitives.ReadUInt64BigEndian(Take(8));

    public short I16() => unchecked((short)U16());

    public int I32() => unchecked((int)U32());

    public byte[] Bytes(int count) => Take(count).ToArray();

    public void Skip(int count) => Take(count);

    public byte[] Rest() => Take(Remaining).ToArray();
}

// MARK: - TCP control framing

/// <summary><c>[magic "TM":2][version:1][type:1][length:u32][payload]</c></summary>
public sealed record ControlFrame(ControlMessageType Type, byte[] Payload)
{
    public ControlFrame(ControlMessageType type) : this(type, []) { }

    public static int MaxPayload(ControlMessageType type) => type switch
    {
        ControlMessageType.TcpVideoFrame => ProtocolConstants.MaxTcpVideoPayload,
        ControlMessageType.CameraFrame => CameraFramePayload.MaxSize,
        _ => ProtocolConstants.MaxTcpPayload,
    };

    public byte[] Encode() => EncodeFrame(Type, Payload);

    public static byte[] EncodeFrame(ControlMessageType type, ReadOnlySpan<byte> payload)
    {
        var bytes = new byte[ProtocolConstants.TcpHeaderSize + payload.Length];
        WriteHeader(bytes, type, payload.Length);
        payload.CopyTo(bytes.AsSpan(ProtocolConstants.TcpHeaderSize));
        return bytes;
    }

    public static void WriteHeader(Span<byte> destination, ControlMessageType type, int payloadLength)
    {
        ProtocolConstants.TcpMagic.CopyTo(destination);
        destination[2] = ProtocolConstants.Version;
        destination[3] = (byte)type;
        BinaryPrimitives.WriteUInt32BigEndian(destination[4..], (uint)payloadLength);
    }

    /// <summary>
    /// Returns null while the buffer holds less than one whole frame. Throws as soon as the header is
    /// invalid, so a hostile length is rejected before anything is buffered for it.
    /// </summary>
    public static (ControlFrame Frame, int BytesConsumed)? Decode(ReadOnlySpan<byte> buffer)
    {
        var magic = ProtocolConstants.TcpMagic;
        if (buffer.Length < ProtocolConstants.TcpHeaderSize)
        {
            // Fail fast on garbage even before the header is complete.
            for (var i = 0; i < Math.Min(2, buffer.Length); i++)
            {
                if (buffer[i] != magic[i]) throw new ProtocolException(ProtocolErrorKind.InvalidMagic);
            }
            return null;
        }
        if (buffer[0] != magic[0] || buffer[1] != magic[1]) throw new ProtocolException(ProtocolErrorKind.InvalidMagic);
        var version = buffer[2];
        if (version != ProtocolConstants.Version)
        {
            throw new ProtocolException(ProtocolErrorKind.UnsupportedVersion, version.ToString());
        }
        var rawType = buffer[3];
        if (!WireEnums.IsDefined((ControlMessageType)rawType))
        {
            throw new ProtocolException(ProtocolErrorKind.UnknownMessageType, rawType.ToString());
        }
        var type = (ControlMessageType)rawType;
        var length = BinaryPrimitives.ReadUInt32BigEndian(buffer[4..]);
        if (length > (uint)MaxPayload(type)) throw new ProtocolException(ProtocolErrorKind.PayloadTooLarge, length.ToString());
        if (buffer.Length - ProtocolConstants.TcpHeaderSize < length) return null;
        var payload = buffer.Slice(ProtocolConstants.TcpHeaderSize, (int)length).ToArray();
        return (new ControlFrame(type, payload), ProtocolConstants.TcpHeaderSize + (int)length);
    }
}

// MARK: - Control payloads

public sealed record HelloPayload(
    ushort UdpPort, ushort Width, ushort Height, byte Fps, ushort BitrateKbps, TransportMode Transport,
    ClientCapabilities Capabilities = ClientCapabilities.None, ClientCapabilitiesExt CapabilitiesExt = ClientCapabilitiesExt.None)
{
    /// <summary>10 bytes from v1's first release plus the optional capabilities byte.</summary>
    public const int Size = 11;

    public byte[] Encode() => new ByteWriter(Size)
        .U16(UdpPort).U16(Width).U16(Height).U8(Fps).U16(BitrateKbps).U8((byte)Transport).U8((byte)Capabilities)
        .ToArray();

    public static HelloPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var udpPort = r.U16();
        var width = r.U16();
        var height = r.U16();
        var fps = r.U8();
        var bitrate = r.U16();
        var rawTransport = r.U8();
        if (rawTransport > 1) throw ProtocolException.Invalid($"transport={rawTransport}");
        var capabilities = (ClientCapabilities)(r.Remaining > 0 ? r.U8() : 0);
        var capabilitiesExt = ClientCapabilitiesExt.None;
        if (r.Remaining > HelloIdentity.IdSize)
        {
            r.Skip(HelloIdentity.IdSize);
            var nameLen = r.U8();
            if (r.Remaining > nameLen)
            {
                r.Skip(nameLen);
                capabilitiesExt = (ClientCapabilitiesExt)r.U8();
            }
        }
        return new HelloPayload(udpPort, width, height, fps, bitrate, (TransportMode)rawTransport, capabilities, capabilitiesExt);
    }
}

public sealed record AuthOkPayload(
    ulong SessionId, ushort Width, ushort Height, byte Fps, TransportMode Transport,
    InputState InputState = InputState.Unavailable, AudioState AudioState = AudioState.Unavailable)
{
    /// <summary>14 bytes from v1's first release, plus optional input state (14) and audio state (15).</summary>
    public const int Size = 16;

    public byte[] Encode() => new ByteWriter(Size)
        .U64(SessionId).U16(Width).U16(Height).U8(Fps).U8((byte)Transport).U8((byte)InputState).U8((byte)AudioState)
        .ToArray();

    public static AuthOkPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var sessionId = r.U64();
        var width = r.U16();
        var height = r.U16();
        var fps = r.U8();
        var raw = r.U8();
        if (raw > 1) throw ProtocolException.Invalid($"transport={raw}");
        var inputState = WireEnums.ToInputState(r.Remaining > 0 ? r.U8() : (byte)0);
        var audioState = WireEnums.ToAudioState(r.Remaining > 0 ? r.U8() : (byte)0);
        return new AuthOkPayload(sessionId, width, height, fps, (TransportMode)raw, inputState, audioState);
    }
}

/// <summary>Single on/off byte payloads (setAudio, setInputLock, micRequest).</summary>
public static class TogglePayload
{
    public static byte[] Encode(bool enabled) => [enabled ? (byte)1 : (byte)0];

    public static bool Decode(ReadOnlySpan<byte> data, string name)
    {
        var r = new ByteReader(data);
        var raw = r.U8();
        if (raw > 1) throw ProtocolException.Invalid($"{name}={raw}");
        return raw == 1;
    }
}

/// <summary>[state:1][reason:1]. A payload without the reason byte decodes as None.</summary>
public sealed record InputLockStatusPayload(InputLockState State, InputLockReason Reason = InputLockReason.None)
{
    public byte[] Encode() => [(byte)State, (byte)Reason];

    public static InputLockStatusPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var state = WireEnums.ToInputLockState(r.U8());
        var reason = WireEnums.ToInputLockReason(r.Remaining > 0 ? r.U8() : (byte)0);
        return new InputLockStatusPayload(state, reason);
    }
}

/// <summary>SPS / PPS as raw NAL units (no start code).</summary>
public sealed record VideoConfigPayload(byte[] Sps, byte[] Pps)
{
    public byte[] Encode() => new ByteWriter(4 + Sps.Length + Pps.Length)
        .U16((ushort)Sps.Length).Bytes(Sps).U16((ushort)Pps.Length).Bytes(Pps).ToArray();

    public static VideoConfigPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var sps = r.Bytes(r.U16());
        var pps = r.Bytes(r.U16());
        if (sps.Length == 0 || pps.Length == 0) throw ProtocolException.Invalid("empty parameter set");
        return new VideoConfigPayload(sps, pps);
    }
}

public readonly record struct RequestIdrPayload(uint LastGoodSeq)
{
    public byte[] Encode() => new ByteWriter(4).U32(LastGoodSeq).ToArray();

    public static RequestIdrPayload Decode(ReadOnlySpan<byte> data) => new(new ByteReader(data).U32());
}

public readonly record struct VideoAckPayload(uint FrameSeq)
{
    public const int Size = 4;

    public byte[] Encode() => new ByteWriter(Size).U32(FrameSeq).ToArray();

    public static VideoAckPayload Decode(ReadOnlySpan<byte> data) => new(new ByteReader(data).U32());
}

public readonly record struct UpdateParamsPayload(byte Fps, ushort BitrateKbps)
{
    public byte[] Encode() => new ByteWriter(3).U8(Fps).U16(BitrateKbps).ToArray();

    public static UpdateParamsPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        return new UpdateParamsPayload(r.U8(), r.U16());
    }

    /// <summary>Server-side bounds: fps ∈ {15, 30, 60}, bitrate ∈ 500...6000 kbps.</summary>
    public UpdateParamsPayload Validated()
    {
        if (!ProtocolConstants.ValidFps.Contains(Fps)) throw ProtocolException.Invalid($"fps={Fps}");
        if (!ProtocolConstants.IsValidBitrate(BitrateKbps)) throw ProtocolException.Invalid($"bitrateKbps={BitrateKbps}");
        return this;
    }
}

public readonly record struct PingPayload(ulong TimestampMs)
{
    public byte[] Encode() => new ByteWriter(8).U64(TimestampMs).ToArray();

    public static PingPayload Decode(ReadOnlySpan<byte> data) => new(new ByteReader(data).U64());
}

/// <summary>Payloads that are a single state byte (inputStatus, audioStatus, micStatus).</summary>
public static class StatePayload
{
    public static byte[] Encode(byte state) => [state];

    public static byte Decode(ReadOnlySpan<byte> data) => new ByteReader(data).U8();
}

/// <summary>[features:1]. Unknown bits are ignored, so later hosts can add features.</summary>
public readonly record struct InputFeaturesPayload(HostInputFeatures Features)
{
    public byte[] Encode() => [(byte)Features];

    public static InputFeaturesPayload Decode(ReadOnlySpan<byte> data) => new((HostInputFeatures)new ByteReader(data).U8());
}
