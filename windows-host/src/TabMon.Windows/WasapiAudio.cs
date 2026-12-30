using System.Buffers.Binary;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using TabMon.Host;

namespace TabMon.Windows;

/// <summary>Enumerates Windows render endpoints and identifies virtual microphone cables (e.g. VB-CABLE).</summary>
internal static class WindowsAudioDevices
{
    private static readonly string[] VirtualCableMarkers =
    [
        "cable input",
        "vb-audio",
        "virtual audio cable",
        "voicemeeter input",
        "line 1",
    ];

    public static bool IsVirtualCable(string friendlyName) =>
        VirtualCableMarkers.Any(marker => friendlyName.Contains(marker, StringComparison.OrdinalIgnoreCase));

    public static IReadOnlyList<AudioDeviceInfo> ListOutputs()
    {
        try
        {
            using var enumerator = new MMDeviceEnumerator();
            var list = new List<AudioDeviceInfo>();
            foreach (var device in enumerator.EnumerateAudioEndPoints(DataFlow.Render, DeviceState.Active))
            {
                using (device)
                {
                    var name = device.FriendlyName;
                    list.Add(new AudioDeviceInfo(device.ID, name, IsVirtualCable(name)));
                }
            }
            return list;
        }
        catch (Exception e)
        {
            Log.Debug($"Gagal membaca daftar perangkat audio: {e.Message}");
            return [];
        }
    }

    public static string? FindPreferredVirtualCableId() =>
        ListOutputs().FirstOrDefault(d => d.IsVirtualCable)?.Id;
}

/// <summary>System audio output capture via WASAPI loopback on the default Windows playback device.</summary>
internal sealed class WasapiAudioCapture : IAudioCapture
{
    private readonly Lock _gate = new();
    private WasapiLoopbackCapture? _capture;
    private Action<byte[], int, int, int, bool>? _onPcm;
    private bool _stopping;

    public event Action<string>? Stopped;

    public void Start(Action<byte[], int, int, int, bool> onPcm)
    {
        lock (_gate)
        {
            StopLocked();
            _stopping = false;
            _onPcm = onPcm;
            var capture = new WasapiLoopbackCapture();
            var format = capture.WaveFormat;
            capture.DataAvailable += (_, e) => OnDataAvailable(format, e);
            capture.RecordingStopped += (_, e) => OnRecordingStopped(e);
            capture.StartRecording();
            _capture = capture;
        }
    }

    public void Stop()
    {
        lock (_gate) StopLocked();
    }

    public void Dispose() => Stop();

    private void StopLocked()
    {
        _stopping = true;
        _onPcm = null;
        if (_capture is { } capture)
        {
            _capture = null;
            try
            {
                capture.StopRecording();
            }
            catch (Exception)
            {
            }
            capture.Dispose();
        }
    }

    private static readonly Guid SubtypeIeeeFloat = new("00000003-0000-0010-8000-00aa00389b71");
    private static readonly Guid SubtypePcm = new("00000001-0000-0010-8000-00aa00389b71");

    private void OnDataAvailable(WaveFormat format, WaveInEventArgs e)
    {
        Action<byte[], int, int, int, bool>? callback;
        lock (_gate) callback = _onPcm;
        if (callback is null || e.BytesRecorded <= 0) return;

        var sampleRate = format.SampleRate;
        var channels = format.Channels;
        var isFloat = format.Encoding == WaveFormatEncoding.IeeeFloat
            || (format is WaveFormatExtensible extFloat && extFloat.SubFormat == SubtypeIeeeFloat);
        var isPcm = format.Encoding == WaveFormatEncoding.Pcm
            || (format is WaveFormatExtensible extPcm && extPcm.SubFormat == SubtypePcm);

        if (isFloat && format.BitsPerSample == 32)
        {
            callback(e.Buffer, e.BytesRecorded, sampleRate, channels, true);
        }
        else if (isPcm && format.BitsPerSample == 16)
        {
            callback(e.Buffer, e.BytesRecorded, sampleRate, channels, false);
        }
        else if (isPcm && format.BitsPerSample is 24 or 32)
        {
            var bytesPerSample = format.BitsPerSample / 8;
            var totalSamples = e.BytesRecorded / bytesPerSample;
            var converted = new byte[totalSamples * 4];
            for (var i = 0; i < totalSamples; i++)
            {
                var off = i * bytesPerSample;
                float sample;
                if (bytesPerSample == 3)
                {
                    var raw = (e.Buffer[off] << 8) | (e.Buffer[off + 1] << 16) | (e.Buffer[off + 2] << 24);
                    sample = raw / 2_147_483_648f;
                }
                else
                {
                    sample = BinaryPrimitives.ReadInt32LittleEndian(e.Buffer.AsSpan(off)) / 2_147_483_648f;
                }
                BinaryPrimitives.WriteSingleLittleEndian(converted.AsSpan(i * 4), sample);
            }
            callback(converted, converted.Length, sampleRate, channels, true);
        }
    }

    private void OnRecordingStopped(StoppedEventArgs e)
    {
        bool unexpected;
        lock (_gate) unexpected = !_stopping;
        if (unexpected) Stopped?.Invoke(e.Exception?.Message ?? "perangkat audio berubah");
    }
}

/// <summary>
/// Plays the tablet's 16 kHz mono microphone into a chosen Windows audio render device (automatically
/// picking a virtual cable such as VB-CABLE Input when no device id is specified).
/// </summary>
internal sealed class WasapiMicOutput : IMicOutput
{
    private readonly MMDevice _device;
    private readonly WasapiOut _player;
    private readonly MicJitterBuffer _jitter = new();
    private bool _disposed;

    private WasapiMicOutput(MMDevice device)
    {
        _device = device;
        DeviceName = device.FriendlyName;
        var provider = new JitterWaveProvider(_jitter, device.AudioClient.MixFormat);
        _player = new WasapiOut(device, AudioClientShareMode.Shared, useEventSync: true, latency: 40);
        _player.Init(provider);
    }

    public string DeviceName { get; }

    public bool IsRunning => _player.PlaybackState == PlaybackState.Playing;

    /// <summary>
    /// Opens the requested render device, or the first detected virtual audio cable if null.
    /// Never falls back silently to speakers to avoid microphone feedback loops.
    /// </summary>
    public static WasapiMicOutput? TryCreate(string? deviceId)
    {
        var targetId = string.IsNullOrWhiteSpace(deviceId) ? WindowsAudioDevices.FindPreferredVirtualCableId() : deviceId;
        if (string.IsNullOrWhiteSpace(targetId)) return null;
        using var enumerator = new MMDeviceEnumerator();
        var device = enumerator.GetDevice(targetId);
        try
        {
            return new WasapiMicOutput(device);
        }
        catch
        {
            device.Dispose();
            throw;
        }
    }

    public void Start()
    {
        _jitter.Reset();
        _player.Play();
    }

    public void Enqueue(short[] mono16kSamples, uint seq)
    {
        if (!_disposed) _jitter.Push(mono16kSamples, seq);
    }

    public void Stop()
    {
        try
        {
            _player.Stop();
        }
        catch (Exception)
        {
        }
        _jitter.Reset();
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        Stop();
        _player.Dispose();
        _device.Dispose();
    }

    private sealed class JitterWaveProvider : IWaveProvider
    {
        private readonly MicJitterBuffer _jitter;
        private readonly int _sampleRate;
        private readonly int _channels;
        private float[] _scratch = [];

        public JitterWaveProvider(MicJitterBuffer jitter, WaveFormat mixFormat)
        {
            _jitter = jitter;
            _sampleRate = mixFormat.SampleRate;
            _channels = mixFormat.Channels;
            WaveFormat = WaveFormat.CreateIeeeFloatWaveFormat(_sampleRate, _channels);
        }

        public WaveFormat WaveFormat { get; }

        public int Read(byte[] buffer, int offset, int count)
        {
            var floatCount = count / 4;
            if (_scratch.Length < floatCount) _scratch = new float[floatCount];
            var written = _jitter.ReadFloat32(_scratch.AsSpan(0, floatCount), _sampleRate, _channels);
            Buffer.BlockCopy(_scratch, 0, buffer, offset, written * 4);
            return written * 4;
        }
    }
}
