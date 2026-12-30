using System.ComponentModel;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using SharpGen.Runtime;
using TabMon.Core;
using TabMon.Host;

namespace TabMon.Windows;

/// <summary>
/// The host on Windows 10 21H2 or later: Desktop Duplication (primary or extended monitor), Media
/// Foundation H.264, Win32 SendInput (touch, trackpad, mouse, Windows gestures, keyboard), WASAPI
/// loopback system audio, virtual-cable tablet mic output, DNS-SD, power requests, and qWAVE.
/// </summary>
public sealed class WindowsHostPlatform : IHostPlatform, IDisposable
{
    private readonly Lock _gate = new();
    private readonly List<D3DContext> _retired = [];
    private readonly DisplayPowerRequest _power = new();
    private readonly QosFlows _qos = new();
    private readonly bool _timerRaised;
    private D3DContext? _d3d;
    private string? _selectedDisplay = DisplayInfo.PrimarySelection;
    private string? _resolvedDisplayName;
    private string? _captureProblem;
    private bool _disposed;

    public WindowsHostPlatform()
    {
        // Before any window exists: per-monitor DPI awareness gives duplication real pixels on scaled monitors.
        Native.SetProcessDpiAwarenessContext(Native.DpiAwarenessContextPerMonitorAwareV2);
        // 1 ms timers: the 50 ms tick, frame pacing and UDP retries rely on short sleeps.
        _timerRaised = Native.timeBeginPeriod(1) == 0;
        OptOutOfPowerThrottling();
    }

    public string Name => $"{RuntimeInformation.OSDescription} {RuntimeInformation.OSArchitecture}";

    public bool InputPermitted => true;

    public bool CanCaptureScreen
    {
        get
        {
            lock (_gate) return Device() is not null;
        }
    }

    public bool SupportsSystemAudio => true;

    public bool SupportsMicOutput => true;

    public HostInputFeatures ExtraInputFeatures => HostInputFeatures.WindowsHost;

    public string? SelectedDisplay
    {
        get
        {
            lock (_gate) return _selectedDisplay;
        }
    }

    public void SelectDisplay(string? deviceName)
    {
        lock (_gate)
        {
            var next = string.IsNullOrWhiteSpace(deviceName) ? DisplayInfo.PrimarySelection : deviceName.Trim();
            if (string.Equals(_selectedDisplay, next, StringComparison.OrdinalIgnoreCase)) return;
            _selectedDisplay = next;
            _resolvedDisplayName = null;
            if (_d3d is not null)
            {
                _retired.Add(_d3d);
                _d3d = null;
            }
        }
    }

    public IReadOnlyList<DisplayInfo> ListDisplays() => D3DContext.ListDisplays();

    public IReadOnlyList<AudioDeviceInfo> ListAudioOutputs() => WindowsAudioDevices.ListOutputs();

    /// <summary>Why the screen cannot be captured (no GPU on the selected monitor, Remote Desktop…), or null.</summary>
    public string? CaptureProblem
    {
        get
        {
            lock (_gate) return _captureProblem;
        }
    }

    public IVideoEncoder CreateEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame)
    {
        D3DContext? d3d;
        lock (_gate) d3d = Device();
        var choice = Environment.GetEnvironmentVariable("TABMON_ENCODER")?.Trim().ToLowerInvariant();
        var factories = new List<Func<IVideoEncoder>>();
        if (choice is null or "" or "auto" or "mf" or "hardware") factories.Add(() => new MediaFoundationEncoder(settings, onFrame, d3d));
        if (choice is "software") factories.Add(() => new MediaFoundationEncoder(settings, onFrame, d3d, allowHardware: false));
        if (choice is null or "" or "auto" or "ffmpeg" && FfmpegEncoder.Find() is { } ffmpeg) factories.Add(() => new FfmpegEncoder(settings, onFrame, ffmpeg));
        if (factories.Count == 0) throw new InvalidOperationException($"TABMON_ENCODER={choice} tidak dikenal (auto, hardware, software, ffmpeg)");
        return new FirstWorkingEncoder(settings, factories);
    }

    public IFrameSource? CreateScreenCapture(int width, int height, int fps)
    {
        D3DContext d3d;
        string? targetName;
        lock (_gate)
        {
            d3d = Device() ?? throw new InvalidOperationException(_captureProblem ?? "tidak ada GPU untuk merekam layar");
            targetName = _resolvedDisplayName;
        }
        try
        {
            return new DesktopDuplicationSource(d3d, width, height, fps, targetName);
        }
        catch (SharpGenException e)
        {
            throw new InvalidOperationException(e.Message.Trim(), e);
        }
    }

    public IAudioCapture? CreateAudioCapture() => new WasapiAudioCapture();

    public IMicOutput? CreateMicOutput(string? deviceId = null) => WasapiMicOutput.TryCreate(deviceId);

    public IInputInjector CreateInputInjector(int videoWidth, int videoHeight) => new WindowsInputInjector(videoWidth, videoHeight);

    public IServiceAdvertiser? CreateAdvertiser() =>
        DnsServiceAdvertiser.IsAvailable ? new DnsServiceAdvertiser()
        : DnsSdAdvertiser.IsAvailable ? new DnsSdAdvertiser()
        : null;

    public void SetDisplayKeepAwake(bool keepAwake) => _power.Set(keepAwake);

    public IDisposable? ConfigureVideoSocket(Socket socket, IPEndPoint destination) => _qos.Mark(socket);

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            _d3d?.Dispose();
            _d3d = null;
            foreach (var old in _retired) old.Dispose();
            _retired.Clear();
        }
        _power.Dispose();
        _qos.Dispose();
        if (_timerRaised) Native.timeEndPeriod(1);
    }

    /// <summary>The device on the GPU that drives the primary monitor (for the self-tests).</summary>
    internal D3DContext? CurrentDevice()
    {
        lock (_gate) return Device();
    }

    /// <summary>The device on the GPU that drives the selected monitor, made again after a GPU reset or a monitor change. Under _gate.</summary>
    private D3DContext? Device()
    {
        if (_disposed) return null;
        var resolved = D3DContext.ResolveDisplay(_selectedDisplay);
        var wantedName = resolved?.DeviceName;
        if (_d3d is { } current && !current.IsLost && current.DrivesDisplay(wantedName))
        {
            _resolvedDisplayName = wantedName;
            return current;
        }
        if (_d3d is not null)
        {
            // Frames and encoders may still use it: retire it instead of pulling it from under them.
            _retired.Add(_d3d);
            _d3d = null;
            Log.Info("GPU berubah (reset, atau monitor berpindah): perangkat Direct3D dibuat ulang.");
        }
        try
        {
            _d3d = D3DContext.CreateForDisplay(_selectedDisplay, out var chosen);
            _resolvedDisplayName = chosen?.DeviceName;
            _captureProblem = null;
            Log.Info($"GPU monitor ({chosen?.DeviceName ?? "primary"}): {_d3d.AdapterName}{(_d3d.IsSoftware ? " (software)" : "")}");
        }
        catch (Exception e) when (e is InvalidOperationException or SharpGenException or DllNotFoundException)
        {
            if (_captureProblem != e.Message) Log.Warn($"Layar tidak bisa direkam: {e.Message.Trim()}");
            _captureProblem = e.Message.Trim();
        }
        return _d3d;
    }

    private static void OptOutOfPowerThrottling()
    {
        // Separately: Windows 10 does not know the timer-resolution flag and would refuse both.
        foreach (var mask in new[] { Native.PowerThrottlingExecutionSpeed, Native.PowerThrottlingIgnoreTimerResolution })
        {
            var state = new Native.ProcessPowerThrottlingState { Version = Native.PowerThrottlingCurrentVersion, ControlMask = mask, StateMask = 0 };
            Native.SetProcessInformation(Native.GetCurrentProcess(), Native.ProcessPowerThrottling, ref state, (uint)Marshal.SizeOf<Native.ProcessPowerThrottlingState>());
        }
    }
}

/// <summary>Keeps the displays (and the PC) awake while the tablet shows the screen; visible in powercfg /requests.</summary>
internal sealed class DisplayPowerRequest : IDisposable
{
    private readonly Lock _gate = new();
    private nint _request;
    private nint _reason;
    private bool _active;

    public void Set(bool keepAwake)
    {
        lock (_gate)
        {
            if (keepAwake == _active) return;
            if (_request == 0)
            {
                if (!keepAwake) return;
                _reason = Marshal.StringToHGlobalUni("TabMon: tablet sedang menampilkan layar");
                var context = new Native.ReasonContext { Version = 0, Flags = Native.PowerRequestContextSimpleString, SimpleReasonString = _reason };
                var request = Native.PowerCreateRequest(ref context);
                if (request is 0 or -1)
                {
                    Log.Debug($"PowerCreateRequest gagal ({Marshal.GetLastPInvokeError()})");
                    return;
                }
                _request = request;
            }
            if (keepAwake)
            {
                Native.PowerSetRequest(_request, Native.PowerRequestDisplayRequired);
                Native.PowerSetRequest(_request, Native.PowerRequestSystemRequired);
            }
            else
            {
                Native.PowerClearRequest(_request, Native.PowerRequestDisplayRequired);
                Native.PowerClearRequest(_request, Native.PowerRequestSystemRequired);
            }
            _active = keepAwake;
        }
    }

    public void Dispose()
    {
        Set(false);
        lock (_gate)
        {
            if (_request != 0) Native.CloseHandle(_request);
            _request = 0;
            if (_reason != 0) Marshal.FreeHGlobal(_reason);
            _reason = 0;
        }
    }
}

/// <summary>
/// qWAVE: Windows ignores IP_TOS from ordinary programs, but marks an "audio/video" flow (DSCP CS5,
/// Wi-Fi access category VI) for anyone who asks this way.
/// </summary>
internal sealed class QosFlows : IDisposable
{
    private readonly Lock _gate = new();
    private nint _handle;
    private bool _unavailable;

    public IDisposable? Mark(Socket socket)
    {
        lock (_gate)
        {
            if (_unavailable) return null;
            try
            {
                if (_handle == 0)
                {
                    var version = new Native.QosVersion { MajorVersion = 1, MinorVersion = 0 };
                    if (!Native.QOSCreateHandle(ref version, out _handle))
                    {
                        _unavailable = true;
                        Log.Debug($"qWAVE tidak tersedia ({Marshal.GetLastPInvokeError()}); video tanpa tanda QoS.");
                        return null;
                    }
                }
                uint flowId = 0;
                var socketHandle = socket.Handle;
                if (!Native.QOSAddSocketToFlow(_handle, socketHandle, 0, Native.QosTrafficTypeAudioVideo, Native.QosNonAdaptiveFlow, ref flowId))
                {
                    Log.Debug($"qWAVE menolak socket video ({Marshal.GetLastPInvokeError()}).");
                    return null;
                }
                return new Flow(this, socketHandle, flowId);
            }
            catch (Exception e) when (e is DllNotFoundException or EntryPointNotFoundException)
            {
                _unavailable = true;
                return null;
            }
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_handle != 0) Native.QOSCloseHandle(_handle);
            _handle = 0;
            _unavailable = true;
        }
    }

    private void Remove(nint socket, uint flowId)
    {
        lock (_gate)
        {
            if (_handle != 0) Native.QOSRemoveSocketFromFlow(_handle, socket, flowId, 0);
        }
    }

    private sealed class Flow(QosFlows owner, nint socket, uint flowId) : IDisposable
    {
        private int _removed;

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _removed, 1) == 0) owner.Remove(socket, flowId);
        }
    }
}

/// <summary>Starts the first encoder that works (Media Foundation, then ffmpeg) and passes everything to it.</summary>
internal sealed class FirstWorkingEncoder(EncoderSettings settings, IReadOnlyList<Func<IVideoEncoder>> factories) : IVideoEncoder
{
    private IVideoEncoder? _inner;

    public string Description => _inner?.Description ?? "(belum jalan)";

    public int Fps => _inner?.Fps ?? settings.Fps;

    public int BitrateKbps => _inner?.BitrateKbps ?? settings.BitrateKbps;

    public event Action<byte[], byte[]>? ParameterSetsChanged;

    /// <summary>The encoder that is running, for the self-tests.</summary>
    public IVideoEncoder? Inner => _inner;

    public void Start()
    {
        if (_inner is not null) return;
        var errors = new List<string>();
        foreach (var factory in factories)
        {
            IVideoEncoder? encoder = null;
            try
            {
                encoder = factory();
                encoder.ParameterSetsChanged += Forward;
                encoder.Start();
                _inner = encoder;
                return;
            }
            catch (Exception e) when (e is InvalidOperationException or NotSupportedException or COMException or Win32Exception or SharpGenException)
            {
                errors.Add(e.Message.Trim());
                if (encoder is not null)
                {
                    encoder.ParameterSetsChanged -= Forward;
                    encoder.Dispose();
                }
                if (errors.Count < factories.Count) Log.Warn($"Encoder tidak bisa dipakai ({e.Message.Trim()}); mencoba yang berikutnya.");
            }
        }
        throw new InvalidOperationException(string.Join("; ", errors));
    }

    public void Stop() => _inner?.Stop();

    public void ForceKeyframe() => _inner?.ForceKeyframe();

    public void Update(int fps, int bitrateKbps) => _inner?.Update(fps, bitrateKbps);

    public void Encode(VideoFrame frame, ulong ptsUs) => _inner?.Encode(frame, ptsUs);

    public EncoderStats TakeStats() => _inner?.TakeStats() ?? default;

    public void Dispose()
    {
        if (_inner is { } inner)
        {
            inner.ParameterSetsChanged -= Forward;
            inner.Dispose();
        }
        _inner = null;
    }

    private void Forward(byte[] sps, byte[] pps) => ParameterSetsChanged?.Invoke(sps, pps);
}
