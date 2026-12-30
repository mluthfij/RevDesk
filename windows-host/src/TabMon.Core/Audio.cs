namespace TabMon.Core;

/// <summary>Constants shared by host and Android client for v1 IMA-ADPCM audio streaming.</summary>
public static class AudioConstants
{
    public static ReadOnlySpan<byte> UdpMagic => "TA"u8;
    public const int UdpHeaderSize = 12; // magic(2) + version(1) + flags(1) + sessionId(8)
    public const int FrameHeaderSize = 10; // seq(4) + sampleRate(2) + channels(1) + flags(1) + sampleCount(2)
    public const int ChannelStateSize = 4; // predictor(i16) + stepIndex(u8) + reserved(u8)
    public const int SampleRate = 48_000;
    public const int Channels = 2;
    public const int SamplesPerPacket = 960; // 20 ms at 48 kHz
    public const int MaxSamplesPerPacket = 1_024;

    public static int FrameByteSize(int sampleCount, int channels = Channels) =>
        FrameHeaderSize + channels * ChannelStateSize + (sampleCount * channels + 1) / 2;

    public static int UdpPacketSize(int sampleCount, int channels = Channels) =>
        UdpHeaderSize + FrameByteSize(sampleCount, channels);
}

public readonly record struct AudioFrameHeader(uint Seq, ushort SampleRate, byte Channels, byte Flags, ushort SampleCount);

public sealed record DecodedAudioFrame(AudioFrameHeader Header, short[] Samples);

/// <summary>
/// Stateful stereo IMA-ADPCM encoder. Each emitted packet carries its starting predictor and
/// stepIndex per channel so a lost packet never corrupts subsequent packets on the decoder.
/// </summary>
public struct ImaAdpcmEncoder
{
    private int _predictorL;
    private int _stepIndexL;
    private int _predictorR;
    private int _stepIndexR;

    public void Reset()
    {
        _predictorL = 0;
        _stepIndexL = 0;
        _predictorR = 0;
        _stepIndexR = 0;
    }

    /// <summary>
    /// Encodes <paramref name="interleavedSamples"/> only if at least one sample is non-zero; returns
    /// null on exact digital silence so idle host audio does not consume Wi-Fi airtime.
    /// </summary>
    public byte[]? EncodePacketIfNonSilent(uint seq, ReadOnlySpan<short> interleavedSamples)
    {
        if (ImaAdpcmCodec.IsAllZero(interleavedSamples))
        {
            Reset();
            return null;
        }
        return EncodePacket(seq, interleavedSamples);
    }

    /// <summary>Encodes stereo interleaved PCM16 samples (count even, 1..1024 frames) into a wire AudioFrame.</summary>
    public byte[]? EncodePacket(uint seq, ReadOnlySpan<short> interleavedSamples)
    {
        var count = interleavedSamples.Length;
        if (count < 2 || count % 2 != 0) return null;
        var frames = count / 2;
        if (frames > AudioConstants.MaxSamplesPerPacket) return null;

        var totalBytes = AudioConstants.FrameByteSize(frames, AudioConstants.Channels);
        var writer = new ByteWriter(totalBytes)
            .U32(seq)
            .U16(AudioConstants.SampleRate)
            .U8(AudioConstants.Channels)
            .U8(0)
            .U16((ushort)frames)
            .I16((short)_predictorL)
            .U8((byte)_stepIndexL)
            .U8(0)
            .I16((short)_predictorR)
            .U8((byte)_stepIndexR)
            .U8(0);

        for (var i = 0; i < frames; i++)
        {
            var left = ImaAdpcmCodec.EncodeSample(interleavedSamples[i * 2], ref _predictorL, ref _stepIndexL);
            var right = ImaAdpcmCodec.EncodeSample(interleavedSamples[i * 2 + 1], ref _predictorR, ref _stepIndexR);
            writer.U8((byte)((left & 0x0F) | ((right & 0x0F) << 4)));
        }
        return writer.ToArray();
    }
}

/// <summary>Pure DVI/IMA-ADPCM tables, stereo frame codec, and UDP "TA" framing.</summary>
public static class ImaAdpcmCodec
{
    private static readonly int[] IndexTable =
    [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8,
    ];

    private static readonly int[] StepTable =
    [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1_060, 1_166, 1_282, 1_411, 1_552, 1_707, 1_878, 2_066,
        2_272, 2_499, 2_749, 3_024, 3_327, 3_660, 4_026, 4_428, 4_871, 5_358,
        5_894, 6_484, 7_132, 7_845, 8_630, 9_493, 10_442, 11_487, 12_635, 13_899,
        15_289, 16_818, 18_500, 20_350, 22_385, 24_623, 27_086, 29_794, 32_767,
    ];

    public static bool IsAllZero(ReadOnlySpan<short> samples)
    {
        foreach (var sample in samples)
        {
            if (sample != 0) return false;
        }
        return true;
    }

    internal static int EncodeSample(short sample, ref int predictor, ref int stepIndex)
    {
        var step = StepTable[stepIndex];
        var diff = sample - predictor;
        var nibble = 0;
        if (diff < 0)
        {
            nibble = 8;
            diff = -diff;
        }
        var vpdiff = step >> 3;
        if (diff >= step)
        {
            nibble |= 4;
            diff -= step;
            vpdiff += step;
        }
        var stepHalf = step >> 1;
        if (diff >= stepHalf)
        {
            nibble |= 2;
            diff -= stepHalf;
            vpdiff += stepHalf;
        }
        var stepQuarter = step >> 2;
        if (diff >= stepQuarter)
        {
            nibble |= 1;
            vpdiff += stepQuarter;
        }
        predictor += (nibble & 8) != 0 ? -vpdiff : vpdiff;
        predictor = Math.Clamp(predictor, short.MinValue, short.MaxValue);
        stepIndex = Math.Clamp(stepIndex + IndexTable[nibble], 0, 88);
        return nibble;
    }

    internal static short DecodeNibble(int nibble, ref int predictor, ref int stepIndex)
    {
        var masked = nibble & 0x0F;
        var step = StepTable[stepIndex];
        var vpdiff = step >> 3;
        if ((masked & 4) != 0) vpdiff += step;
        if ((masked & 2) != 0) vpdiff += step >> 1;
        if ((masked & 1) != 0) vpdiff += step >> 2;
        predictor += (masked & 8) != 0 ? -vpdiff : vpdiff;
        predictor = Math.Clamp(predictor, short.MinValue, short.MaxValue);
        stepIndex = Math.Clamp(stepIndex + IndexTable[masked], 0, 88);
        return (short)predictor;
    }

    public static DecodedAudioFrame DecodeFrame(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var seq = r.U32();
        var sampleRate = r.U16();
        var channels = r.U8();
        var flags = r.U8();
        var sampleCount = r.U16();
        if (sampleRate != AudioConstants.SampleRate) throw ProtocolException.Invalid($"sampleRate={sampleRate}");
        if (channels != AudioConstants.Channels) throw ProtocolException.Invalid($"channels={channels}");
        if (sampleCount is < 1 or > AudioConstants.MaxSamplesPerPacket) throw ProtocolException.Invalid($"sampleCount={sampleCount}");
        var expected = AudioConstants.FrameByteSize(sampleCount, channels);
        if (data.Length != expected) throw ProtocolException.Invalid($"audio frame size={data.Length}, expected={expected}");

        int predictorL = r.I16();
        int stepIndexL = r.U8();
        _ = r.U8();
        int predictorR = r.I16();
        int stepIndexR = r.U8();
        _ = r.U8();
        if (stepIndexL > 88 || stepIndexR > 88) throw ProtocolException.Invalid("stepIndex out of range");

        var samples = new short[sampleCount * 2];
        for (var i = 0; i < sampleCount; i++)
        {
            var packed = r.U8();
            samples[i * 2] = DecodeNibble(packed & 0x0F, ref predictorL, ref stepIndexL);
            samples[i * 2 + 1] = DecodeNibble((packed >> 4) & 0x0F, ref predictorR, ref stepIndexR);
        }
        return new DecodedAudioFrame(new AudioFrameHeader(seq, sampleRate, channels, flags, sampleCount), samples);
    }

    public static byte[] WrapUdp(ReadOnlySpan<byte> frame, ulong sessionId) => new ByteWriter(AudioConstants.UdpHeaderSize + frame.Length)
        .Bytes(AudioConstants.UdpMagic)
        .U8(ProtocolConstants.Version)
        .U8(0)
        .U64(sessionId)
        .Bytes(frame)
        .ToArray();

    public static byte[]? UnwrapUdp(ReadOnlySpan<byte> datagram, ulong expectedSessionId)
    {
        if (datagram.Length < AudioConstants.UdpHeaderSize + AudioConstants.FrameHeaderSize ||
            datagram.Length > ProtocolConstants.MaxUdpDatagram)
        {
            return null;
        }
        var r = new ByteReader(datagram);
        if (r.U8() != AudioConstants.UdpMagic[0] || r.U8() != AudioConstants.UdpMagic[1] || r.U8() != ProtocolConstants.Version)
        {
            return null;
        }
        _ = r.U8();
        if (r.U64() != expectedSessionId) return null;
        return r.Rest();
    }
}

/// <summary>
/// The tablet's microphone on the wire: mono IMA-ADPCM at 16 kHz, 20 ms per frame, carried in
/// <see cref="ControlMessageType.MicFrame"/> over the control channel.
/// </summary>
public static class MicFrameCodec
{
    public const int SampleRate = 16_000;
    public const int SamplesPerFrame = 320; // 20 ms
    public const int MaxSamplesPerFrame = 1_024;

    public static int FrameByteSize(int sampleCount) =>
        AudioConstants.FrameHeaderSize + AudioConstants.ChannelStateSize + (sampleCount + 1) / 2;

    public struct Encoder
    {
        private int _predictor;
        private int _stepIndex;

        public byte[]? Encode(uint seq, ReadOnlySpan<short> samples)
        {
            if (samples.IsEmpty || samples.Length > MaxSamplesPerFrame) return null;
            var w = new ByteWriter(FrameByteSize(samples.Length))
                .U32(seq)
                .U16(SampleRate)
                .U8(1)
                .U8(0)
                .U16((ushort)samples.Length)
                .I16((short)_predictor)
                .U8((byte)_stepIndex)
                .U8(0);
            for (var i = 0; i < samples.Length; i += 2)
            {
                var low = ImaAdpcmCodec.EncodeSample(samples[i], ref _predictor, ref _stepIndex);
                var high = i + 1 < samples.Length
                    ? ImaAdpcmCodec.EncodeSample(samples[i + 1], ref _predictor, ref _stepIndex)
                    : 0;
                w.U8((byte)((low & 0x0F) | ((high & 0x0F) << 4)));
            }
            return w.ToArray();
        }
    }

    public sealed record Frame(uint Seq, short[] Samples);

    public static Frame Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var seq = r.U32();
        var rate = r.U16();
        var channels = r.U8();
        _ = r.U8();
        var count = r.U16();
        if (rate != SampleRate) throw ProtocolException.Invalid($"mic sampleRate={rate}");
        if (channels != 1) throw ProtocolException.Invalid($"mic channels={channels}");
        if (count is < 1 or > MaxSamplesPerFrame) throw ProtocolException.Invalid($"mic sampleCount={count}");
        if (data.Length != FrameByteSize(count)) throw ProtocolException.Invalid($"mic frame size={data.Length}");

        int predictor = r.I16();
        int stepIndex = r.U8();
        _ = r.U8();
        if (stepIndex > 88) throw ProtocolException.Invalid($"mic stepIndex={stepIndex}");

        var samples = new short[count];
        var written = 0;
        while (written < count)
        {
            var packed = r.U8();
            samples[written++] = ImaAdpcmCodec.DecodeNibble(packed & 0x0F, ref predictor, ref stepIndex);
            if (written < count)
            {
                samples[written++] = ImaAdpcmCodec.DecodeNibble((packed >> 4) & 0x0F, ref predictor, ref stepIndex);
            }
        }
        return new Frame(seq, samples);
    }
}
