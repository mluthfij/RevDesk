using System.Buffers.Binary;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// Converts arbitrary interleaved PCM (float32 or int16, mono / stereo / surround, any sample rate)
/// into 20 ms 48 kHz stereo IMA-ADPCM wire packets, skipping exact digital silence.
/// </summary>
public sealed class PcmToAdpcmEncoder
{
    private const int ChunkSamples = AudioConstants.SamplesPerPacket * AudioConstants.Channels;

    private readonly short[] _chunk = new short[ChunkSamples];
    private int _chunkFill;
    private ImaAdpcmEncoder _encoder;
    private uint _nextSeq;

    // Resampler state (when source rate != 48 kHz).
    private double _phase;
    private bool _hasPrev;
    private float _prevL;
    private float _prevR;
    private int _lastRate;

    public void Reset()
    {
        _chunkFill = 0;
        _encoder.Reset();
        _nextSeq = 0;
        _phase = 0;
        _hasPrev = false;
        _prevL = 0;
        _prevR = 0;
        _lastRate = 0;
    }

    public void Process(ReadOnlySpan<byte> pcm, int sampleRate, int channels, bool isFloat, Action<byte[]> emit)
    {
        if (sampleRate <= 0 || channels <= 0) return;
        var bytesPerSample = isFloat ? 4 : 2;
        var frameBytes = channels * bytesPerSample;
        var frameCount = pcm.Length / frameBytes;
        if (frameCount == 0) return;

        if (_lastRate != sampleRate)
        {
            _lastRate = sampleRate;
            _phase = 0;
            _hasPrev = false;
        }

        if (sampleRate == AudioConstants.SampleRate)
        {
            for (var i = 0; i < frameCount; i++)
            {
                var (l, r) = ReadStereoFloat(pcm.Slice(i * frameBytes, frameBytes), channels, isFloat);
                PushStereo(FloatToInt16(l), FloatToInt16(r), emit);
            }
            return;
        }

        var step = sampleRate / (double)AudioConstants.SampleRate;
        var pos = _phase;
        while (pos < frameCount)
        {
            var idx = (int)Math.Floor(pos);
            var frac = (float)(pos - idx);
            float l0, r0, l1, r1;
            if (idx < 0)
            {
                if (_hasPrev)
                {
                    l0 = _prevL;
                    r0 = _prevR;
                }
                else
                {
                    (l0, r0) = ReadStereoFloat(pcm[..frameBytes], channels, isFloat);
                }
                (l1, r1) = ReadStereoFloat(pcm[..frameBytes], channels, isFloat);
                frac = (float)(pos + 1.0);
            }
            else
            {
                (l0, r0) = ReadStereoFloat(pcm.Slice(idx * frameBytes, frameBytes), channels, isFloat);
                if (idx + 1 < frameCount)
                {
                    (l1, r1) = ReadStereoFloat(pcm.Slice((idx + 1) * frameBytes, frameBytes), channels, isFloat);
                }
                else
                {
                    l1 = l0;
                    r1 = r0;
                }
            }
            PushStereo(FloatToInt16(l0 + (l1 - l0) * frac), FloatToInt16(r0 + (r1 - r0) * frac), emit);
            pos += step;
        }
        (_prevL, _prevR) = ReadStereoFloat(pcm.Slice((frameCount - 1) * frameBytes, frameBytes), channels, isFloat);
        _hasPrev = true;
        _phase = pos - frameCount;
    }

    private void PushStereo(short left, short right, Action<byte[]> emit)
    {
        _chunk[_chunkFill++] = left;
        _chunk[_chunkFill++] = right;
        if (_chunkFill < ChunkSamples) return;
        _chunkFill = 0;
        if (_encoder.EncodePacketIfNonSilent(_nextSeq, _chunk) is { } packet)
        {
            _nextSeq = unchecked(_nextSeq + 1);
            emit(packet);
        }
    }

    private static float ReadChannel(ReadOnlySpan<byte> frame, int ch, bool isFloat)
    {
        var slice = frame.Slice(ch * (isFloat ? 4 : 2), isFloat ? 4 : 2);
        return isFloat
            ? BinaryPrimitives.ReadSingleLittleEndian(slice)
            : BinaryPrimitives.ReadInt16LittleEndian(slice) / 32_768f;
    }

    private static (float Left, float Right) ReadStereoFloat(ReadOnlySpan<byte> frame, int channels, bool isFloat)
    {
        if (channels == 1)
        {
            var m = ReadChannel(frame, 0, isFloat);
            return (m, m);
        }
        if (channels == 2) return (ReadChannel(frame, 0, isFloat), ReadChannel(frame, 1, isFloat));

        // 5.1 / 7.1 / surround downmix (WAVEFORMATEXTENSIBLE order: FL, FR, FC, LFE, BL, BR, SL, SR).
        var l = ReadChannel(frame, 0, isFloat);
        var r = ReadChannel(frame, 1, isFloat);
        var c = channels > 2 ? ReadChannel(frame, 2, isFloat) * 0.707f : 0f;
        var extraL = c;
        var extraR = c;
        if (channels > 4) extraL += ReadChannel(frame, 4, isFloat) * 0.707f;
        if (channels > 5) extraR += ReadChannel(frame, 5, isFloat) * 0.707f;
        if (channels > 6) extraL += ReadChannel(frame, 6, isFloat) * 0.5f;
        if (channels > 7) extraR += ReadChannel(frame, 7, isFloat) * 0.5f;
        return (Math.Clamp(l + extraL, -1f, 1f), Math.Clamp(r + extraR, -1f, 1f));
    }

    private static short FloatToInt16(float value)
    {
        if (float.IsNaN(value)) return 0;
        var clamped = Math.Clamp(value, -1f, 1f);
        return (short)Math.Clamp((int)MathF.Round(clamped * 32_767f), short.MinValue, short.MaxValue);
    }
}

/// <summary>
/// Thread-safe jitter buffer for the tablet's 16 kHz mono microphone, matching Mac's MicFeedPlayer
/// timing (60 ms prefill, 200 ms cap) and linearly resampling into the target output device's rate.
/// </summary>
public sealed class MicJitterBuffer
{
    public const int Capacity = MicFrameCodec.SampleRate; // 1 s
    public const int Prefill = MicFrameCodec.SamplesPerFrame * 3; // 60 ms
    public const int MaxBuffered = MicFrameCodec.SamplesPerFrame * 10; // 200 ms

    private readonly Lock _gate = new();
    private readonly float[] _ring = new float[Capacity];
    private int _read;
    private int _buffered;
    private bool _playing;
    private uint? _lastSeq;
    private double _frac;
    private float _current;
    private float _next;
    private bool _primed;

    public int BufferedSamples
    {
        get
        {
            lock (_gate) return _buffered;
        }
    }

    public void Reset()
    {
        lock (_gate)
        {
            _read = 0;
            _buffered = 0;
            _playing = false;
            _lastSeq = null;
            _frac = 0;
            _current = 0;
            _next = 0;
            _primed = false;
        }
    }

    public void Push(ReadOnlySpan<short> mono16kSamples, uint seq)
    {
        lock (_gate)
        {
            // Drop stale / reordered frames (with wraparound check).
            if (_lastSeq is { } last && unchecked((int)(seq - last)) <= 0) return;
            _lastSeq = seq;

            var write = (_read + _buffered) % Capacity;
            foreach (var sample in mono16kSamples)
            {
                _ring[write] = sample / 32_768f;
                write = (write + 1) % Capacity;
                if (_buffered < Capacity) _buffered++;
                else _read = (_read + 1) % Capacity;
            }
            if (_buffered > MaxBuffered)
            {
                var drop = _buffered - Prefill;
                _read = (_read + drop) % Capacity;
                _buffered -= drop;
            }
        }
    }

    /// <summary>Fills <paramref name="output"/> with interleaved float32 samples at the output device's rate.</summary>
    public int ReadFloat32(Span<float> output, int sampleRate, int channels)
    {
        if (sampleRate <= 0 || channels <= 0) return 0;
        var frames = output.Length / channels;
        var step = MicFrameCodec.SampleRate / (double)sampleRate;

        lock (_gate)
        {
            if (!_playing)
            {
                if (_buffered < Prefill)
                {
                    output[..(frames * channels)].Clear();
                    return frames * channels;
                }
                _playing = true;
                _primed = false;
            }

            if (!_primed)
            {
                if (!TryDequeue(out _current))
                {
                    _playing = false;
                    output[..(frames * channels)].Clear();
                    return frames * channels;
                }
                _next = TryDequeue(out var s) ? s : _current;
                _frac = 0;
                _primed = true;
            }

            for (var i = 0; i < frames; i++)
            {
                while (_frac >= 1.0)
                {
                    _frac -= 1.0;
                    _current = _next;
                    if (!TryDequeue(out _next))
                    {
                        _playing = false;
                        _primed = false;
                        output.Slice(i * channels, (frames - i) * channels).Clear();
                        return frames * channels;
                    }
                }
                var sample = _current + (_next - _current) * (float)_frac;
                var baseIdx = i * channels;
                for (var ch = 0; ch < channels; ch++) output[baseIdx + ch] = sample;
                _frac += step;
            }
            return frames * channels;
        }
    }

    private bool TryDequeue(out float sample)
    {
        if (_buffered == 0)
        {
            sample = 0;
            return false;
        }
        sample = _ring[_read];
        _read = (_read + 1) % Capacity;
        _buffered--;
        return true;
    }
}
