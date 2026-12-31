using System.Globalization;
using System.Net.Sockets;
using TabMon.Core;

namespace TabMon.Host;

public sealed record HostConfiguration
{
    public ushort Port { get; init; } = ProtocolConstants.DefaultPort;
    public int Width { get; init; } = ProtocolConstants.DefaultWidth;
    public int Height { get; init; } = ProtocolConstants.DefaultHeight;
    public int DefaultFps { get; init; } = ProtocolConstants.DefaultFps;
    public int DefaultBitrateKbps { get; init; } = ProtocolConstants.DefaultBitrateKbps;
    public required string Pin { get; init; }
    public required string ServiceName { get; init; }

    /// <summary>
    /// Stream a synthetic moving pattern instead of the screen: checks Wi-Fi, decoder and latency on
    /// the tablet without capturing anything.
    /// </summary>
    public bool TestPattern { get; init; }

    /// <summary>Let touches on the tablet click, drag and scroll on this computer.</summary>
    public bool InputEnabled { get; init; } = true;

    /// <summary>Wider timeouts, inflight window, and stricter rate limit for cross-network / VPN links.</summary>
    public bool RemoteMode { get; init; }

    /// <summary>Cloudflare Tunnel mode (wss:// over TCP 443 via cloudflared → loopback WebSocket).</summary>
    public TunnelMode TunnelMode { get; init; } = new TunnelMode.Off();

    /// <summary>Loopback WebSocket port (defaults to port + 1 when a tunnel is on).</summary>
    public ushort? TunnelPort { get; init; }

    /// <summary>Named Tunnel token passed only via cloudflared's TUNNEL_TOKEN environment variable.</summary>
    public string? TunnelToken { get; init; }

    /// <summary>Fixed relay address for a Quick Tunnel so the tablet's saved wss:// URL stays constant.</summary>
    public TunnelRelayConfig? TunnelRelay { get; init; }

    /// <summary>Remembered tablets (pairing without PIN). Null keeps the host PIN-only.</summary>
    public PairedDeviceStore? PairedDevices { get; init; }

    /// <summary>Let the tablet turn on this computer's sound on its speaker.</summary>
    public bool SystemAudioEnabled { get; init; } = true;

    /// <summary>Ask capable tablets to stream their microphone to <see cref="MicOutputDeviceId"/>.</summary>
    public bool MicEnabled { get; init; }

    /// <summary>Target audio render device id for the tablet's microphone (null = auto-select virtual cable).</summary>
    public string? MicOutputDeviceId { get; init; }

    /// <summary>Announce the host over Bonjour so tablets find it without typing an address.</summary>
    public bool Advertise { get; init; } = true;

    /// <summary>Optional platform callback for text copied on the tablet.</summary>
    public Action<ulong, string>? WriteClipboard { get; init; }
    public bool ClipboardFromTabletEnabled { get; init; } = true;
}

/// <summary>Snapshot pushed to the UI (on the session queue) whenever state or stream metrics change.</summary>
public sealed record HostStatus
{
    public bool Running { get; init; }
    public bool DisplayOnline { get; init; }
    public string DisplayDescription { get; init; } = "";
    public string? ClientIP { get; init; }
    public TransportMode? Transport { get; init; }
    public int TargetFps { get; init; }
    public int BitrateKbps { get; init; }
    public int ActualFps { get; init; }
    public int ActualKbps { get; init; }
    public double EncodeMs { get; init; }
    public int AbortedFrames { get; init; }
    public InputState InputState { get; init; } = InputState.Unavailable;
    public InputLockState InputLock { get; init; } = InputLockState.Unavailable;
    public bool LocalNetworkBlocked { get; init; }

    /// <summary>Hex id of the remembered tablet that is connected right now, if any.</summary>
    public string? ActiveDeviceId { get; init; }

    /// <summary>"USB", "LAN", "VPN", "WSS" or "Internet" for the connected tablet.</summary>
    public string? ActiveConnection { get; init; }

    /// <summary>Whether the connected tablet's app can send its clipboard; null when no tablet is connected.</summary>
    public bool? TabletClipboard { get; init; }

    public bool SystemAudioActive { get; init; }

    public MicState? TabletMic { get; init; }

    public TunnelState TunnelState { get; init; } = new TunnelState.Stopped();
}

/// <summary>
/// Orchestrates capture ↔ encoder ↔ network for one tablet at a time.
///
/// Threading: session state lives on the session queue; frames are captured and encoded on the
/// video queue; the control server runs on its own queue; encoder output arrives on the encoder's
/// thread and only touches the lock-protected target.
/// </summary>
public sealed class HostSession : IControlServerDelegate, IDisposable
{
    private sealed record ActiveClient(ulong SessionId, ClientRequest Request, NegotiatedStream Stream);

    private sealed record StreamTarget(ulong SessionId, TransportMode Transport, bool AudioEnabled);

    /// <summary>
    /// After the screen stops changing, the last frame is re-encoded a few times so the encoder can
    /// spend the idle bandwidth sharpening text that was blurred during motion.
    /// </summary>
    private const ulong RefinementDelayNs = 120_000_000;
    private const ulong RefinementSpacingNs = 60_000_000;
    private const int MaxRefinements = 4;

    /// <summary>
    /// The SM-T285's decoder, like many hardware decoders, outputs a frame only once the next one
    /// arrives. When the screen stops changing the last change would wait on the tablet until the
    /// first idle refinement, so the last frame is repeated as soon as no newer frame follows within
    /// about one frame interval. Repeats of unchanged pixels are near-empty P-frames.
    /// </summary>
    private const int FlushRepeats = 2;
    private static readonly TimeSpan TickInterval = TimeSpan.FromMilliseconds(50);
    private const int StatsEveryTicks = 100; // 5 s

    private readonly HostConfiguration _config;
    private readonly IHostPlatform _platform;
    private readonly ControlServer _server;
    private readonly CloudflareTunnelManager _tunnel = new();
    private readonly HttpClient _relayHttp = new() { Timeout = TimeSpan.FromSeconds(10) };
    private readonly ushort? _activeTunnelPort;
    private readonly UdpVideoSender _udpSender;
    private readonly IInputInjector _injector;
    private readonly SerialQueue _main = new("tabmon.session");
    private readonly SerialQueue _video = new("tabmon.video", ThreadPriority.Highest);
    private IServiceAdvertiser? _advertiser;
    private int _relayGeneration;
    private bool _started;

    // Session-queue state.
    private ActiveClient? _client;
    private IFrameSource? _source;
    private IAudioCapture? _audioCapture;
    private readonly PcmToAdpcmEncoder _audioEncoder = new();
    private readonly Lock _audioLock = new();
    private bool _tabletWantsAudio;
    private bool _audioActive;
    private int _audioGeneration;
    private IMicOutput? _micOutput;
    private bool _micEnabled;
    private string? _micOutputDeviceId;
    private bool _displayOnline;
    /// <summary>The tablet is not showing the screen (its File & Terminal page, or TabMon out of sight).</summary>
    private bool _videoPaused;
    private int _generation;
    private bool _keepAwake;
    private HostStatus _status = new();

    // Video-queue state.
    private IVideoEncoder? _encoder;
    private int _videoGeneration = -1;
    private VideoFrame? _lastFrame;
    private ulong _lastCaptureNs;
    private ulong _lastEncodeNs;
    private ulong _lastPtsUs;
    private int _refinementsSent;
    private bool _keyframePending;
    private readonly IdrThrottle _keyframeThrottle = new();
    private QueueTimer? _ticker;
    private int _ticks;
    private QueueTimer? _flushTimer;
    private int _flushRemaining;
    private int _streamFps = 60;
    /// <summary>A screen change waits for the tablet's acknowledgements (see <see cref="ControlServer.VideoPipeHasRoom"/>).</summary>
    private bool _encodeDeferred;
    private int _deferredSinceStats;
    private int _idrRequestsSinceStats;

    // Encoder-thread state (guarded by _targetLock).
    private readonly Lock _targetLock = new();
    private StreamTarget? _target;
    private bool _systemAudioAllowed;
    private bool _clipboardFromTabletEnabled;
    private static readonly System.Text.UTF8Encoding StrictUtf8 = new(false, true);
    private uint _nextFrameSeq;
    /// <summary>
    /// After a frame is lost the tablet cannot decode anything until the next IDR, so P-frames are
    /// not even sent: that bandwidth goes to the keyframe instead.
    /// </summary>
    private bool _skipUntilKeyframe;
    private bool _warnedLocalNetwork;

    public HostSession(HostConfiguration config, IHostPlatform platform)
    {
        _config = config;
        _platform = platform;
        _systemAudioAllowed = config.SystemAudioEnabled;
        _micEnabled = config.MicEnabled;
        _micOutputDeviceId = config.MicOutputDeviceId;
        _clipboardFromTabletEnabled = config.ClipboardFromTabletEnabled;
        _status = _status with { TargetFps = config.DefaultFps, BitrateKbps = config.DefaultBitrateKbps };
        _udpSender = new UdpVideoSender(platform.ConfigureVideoSocket);
        var tunnelOn = !config.TunnelMode.IsOff;
        ushort? tunnelPort = tunnelOn ? config.TunnelPort ?? TunnelConfig.DefaultTunnelPort(config.Port) : null;
        _activeTunnelPort = tunnelPort;
        _server = new ControlServer(
            config.Port, config.Pin, config.ServiceName, config.RemoteMode || tunnelOn, tunnelPort,
            config.PairedDevices, platform.ExtraInputFeatures);
        _tunnel.StateChanged += OnTunnelStateChanged;
        _injector = platform.CreateInputInjector(config.Width, config.Height);
        _injector.TextInputFocused += () => _main.Post(() =>
        {
            if (_client is { } client) _server.SendShowKeyboard(client.SessionId);
        });
    }

    /// <summary>Raised on the session queue whenever the status changes.</summary>
    public event Action<HostStatus>? StatusChanged;

    /// <summary>A listener failed; the host cannot go on.</summary>
    public event Action<string>? FatalError;

    /// <summary>The control port actually bound (useful with port 0 in tests).</summary>
    public ushort Port => _server.Port;

    public ushort? TunnelPort => _server.TunnelPort;

    public HostStatus Status => _main.Send(() => _status);

    /// <summary>
    /// Bonjour TXT. "id" is this host's pairing id (already sent in clear in CHALLENGE), so a paired
    /// tablet finds its host at whatever address DHCP gave it today instead of a stale saved IP.
    /// </summary>
    public static Dictionary<string, string> TxtRecord(HostConfiguration config)
    {
        var txt = new Dictionary<string, string>
        {
            ["v"] = ProtocolConstants.Version.ToString(CultureInfo.InvariantCulture),
            ["w"] = config.Width.ToString(CultureInfo.InvariantCulture),
            ["h"] = config.Height.ToString(CultureInfo.InvariantCulture),
        };
        if (config.PairedDevices is { } paired) txt["id"] = DevicePairing.Hex(paired.HostId);
        return txt;
    }

    // MARK: - Lifecycle

    public void Start()
    {
        if (_started) return;
        _started = true;
        _server.Delegate = this;
        _server.FatalError += message => _main.Post(() => ReportFatalError(message));
        // The control server starts first so the tablet can connect while the rest comes up.
        _server.Start();
        if (_activeTunnelPort is { } wsPort)
        {
            // Only auto-replace a dropped Quick Tunnel when a fixed relay keeps the tablet's URL stable.
            _tunnel.Start(_config.TunnelMode, wsPort, _config.TunnelToken, recoverQuickTunnel: _config.TunnelRelay is not null);
        }
        if (_config.Advertise && _platform.CreateAdvertiser() is { } advertiser)
        {
            try
            {
                advertiser.Start(_config.ServiceName, ProtocolConstants.ServiceType, _server.Port, TxtRecord(_config));
                _advertiser = advertiser;
            }
            catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception or IOException)
            {
                Log.Warn($"Bonjour gagal diaktifkan ({e.Message}); tablet tetap bisa tersambung lewat alamat IP.");
                advertiser.Dispose();
            }
        }
        _main.Send(() =>
        {
            _status = _status with { Running = true };
            if (_config.TestPattern)
            {
                _displayOnline = true;
                _status = _status with { DisplayOnline = true, DisplayDescription = "Mode uji (tanpa rekam layar)" };
                Log.Info("Mode test pattern: tanpa merekam layar; tablet menerima pola bergerak sintetis.");
            }
            else if (_platform.CanCaptureScreen)
            {
                _displayOnline = true;
                _status = _status with { DisplayOnline = true, DisplayDescription = "Monitor utama (dicerminkan)" };
            }
            else
            {
                _status = _status with { DisplayDescription = "Tidak ada sumber layar di platform ini" };
                Log.Warn("Platform ini tidak bisa merekam layar: jalankan dengan --test-pattern.");
            }
            EmitStatus();
        });
        _video.Send(() =>
        {
            _ticker = _video.CreateTimer(Tick);
            _ticker.Schedule(TickInterval, TickInterval);
        });
    }

    public void Shutdown()
    {
        if (!_started) return;
        _started = false;
        _main.Send(() =>
        {
            _relayGeneration++;
            _status = _status with
            {
                Running = false, ClientIP = null, ActiveDeviceId = null, ActiveConnection = null, Transport = null,
                TabletClipboard = null, SystemAudioActive = false, TabletMic = null, DisplayOnline = false,
                InputState = InputState.Unavailable, InputLock = InputLockState.Unavailable,
                TunnelState = new TunnelState.Stopped(),
            };
            EmitStatus();
            _advertiser?.Dispose();
            _advertiser = null;
        });
        _tunnel.Stop();
        _server.Stop();
        _main.Send(() =>
        {
            _client = null;
            _injector.Reset(); // a finger still down must not leave a button held
            _injector.SetMode(InjectorMode.Off);
            StopAudioCapture();
            StopMicOutput();
            StopStreaming();
            _udpSender.Close();
        });
        _video.Send(() =>
        {
            _ticker?.Cancel();
            _ticker = null;
        });
    }

    public void Dispose()
    {
        Shutdown();
        _tunnel.StateChanged -= OnTunnelStateChanged;
        _tunnel.Dispose();
        _relayHttp.Dispose();
        _server.Dispose();
        _udpSender.Dispose();
        _video.Dispose();
        _main.Dispose();
    }

    private void OnTunnelStateChanged(TunnelState state) => _main.Post(() =>
    {
        if (!_started) return;
        _relayGeneration++;
        if (state is TunnelState.Ready ready && _config.TunnelRelay is { } relay &&
            TunnelRelayConfig.QuickTunnelHost(ready.Url) is not null)
        {
            _status = _status with { TunnelState = new TunnelState.Starting() };
            EmitStatus();
            _ = RegisterWithRelayAsync(relay, ready.Url, attempt: 1, _relayGeneration);
            return;
        }
        if (state is TunnelState.Failed failed) Log.Error(failed.Message);
        _status = _status with { TunnelState = state };
        EmitStatus();
    });

    /// <summary>
    /// Tells the relay Worker about the new Quick Tunnel so saved tablets keep the relay's fixed
    /// wss:// address. Falls back to the raw URL during a long outage and keeps retrying.
    /// </summary>
    private async Task RegisterWithRelayAsync(TunnelRelayConfig relay, string quickTunnelUrl, int attempt, int generation)
    {
        while (true)
        {
            using var request = relay.BuildRegisterRequest(quickTunnelUrl);
            if (request is null) return;
            var statusCode = 0;
            string? errorMessage = null;
            try
            {
                using var response = await _relayHttp.SendAsync(request).ConfigureAwait(false);
                statusCode = (int)response.StatusCode;
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException)
            {
                errorMessage = e.Message;
            }

            var retryDelay = _main.Send(() =>
            {
                if (_relayGeneration != generation || !_status.Running) return TimeSpan.Zero;
                if (statusCode == 200)
                {
                    Log.Info($"Relay remains active: {relay.Url} -> New Quick Tunnel registered.");
                    _status = _status with { TunnelState = new TunnelState.Ready(relay.Url) };
                    EmitStatus();
                    return TimeSpan.Zero;
                }
                var reason = errorMessage ?? $"HTTP {statusCode}{(statusCode == 401 ? " (invalid relay token)" : "")}";
                var retry = statusCode is 0 or 408 or 429 or (>= 500 and <= 599);
                if (attempt < 4 && retry)
                {
                    Log.Warn($"Relay is unreachable ({reason}), retrying…");
                    return TimeSpan.FromSeconds(attempt * 2);
                }
                if (_status.TunnelState is not TunnelState.Ready current || current.Url != quickTunnelUrl)
                {
                    Log.Error($"Relay failed ({reason}). Use this Quick Tunnel URL temporarily: {quickTunnelUrl}");
                    _status = _status with { TunnelState = new TunnelState.Ready(quickTunnelUrl) };
                    EmitStatus();
                }
                return retry ? TimeSpan.FromSeconds(30) : TimeSpan.Zero;
            });
            if (retryDelay == TimeSpan.Zero) return;
            if (attempt < 4) attempt++;
            await Task.Delay(retryDelay).ConfigureAwait(false);
        }
    }

    /// <summary>Forgets a remembered tablet and drops its live session.</summary>
    public void RemovePairedDevice(string id)
    {
        _config.PairedDevices?.Remove(id);
        _server.Revoke(id);
    }

    /// <summary>Lets the tablet turn on this computer's sound (it still has its own Audio button).</summary>
    public void SetSystemAudioEnabled(bool enabled) => _main.Post(() =>
    {
        bool changed;
        lock (_targetLock)
        {
            changed = _systemAudioAllowed != enabled;
            _systemAudioAllowed = enabled;
        }
        if (!changed || _client is not { } client || !client.Request.Hello.Capabilities.HasFlag(ClientCapabilities.Audio)) return;
        if (_config.TestPattern || !_platform.SupportsSystemAudio)
        {
            _server.SendAudioStatus(AudioState.Unavailable, client.SessionId);
            return;
        }
        if (enabled)
        {
            _server.SendAudioStatus(AudioState.Off, client.SessionId);
            if (_tabletWantsAudio) UpdateAudioEnabled(true, client.SessionId);
        }
        else
        {
            var wanted = _tabletWantsAudio;
            if (_audioActive) UpdateAudioEnabled(false, client.SessionId);
            _tabletWantsAudio = wanted;
            _server.SendAudioStatus(AudioState.Unavailable, client.SessionId);
        }
    });

    /// <summary>Enables or disables requesting the tablet's microphone and updates the target output device.</summary>
    public void SetMicEnabled(bool enabled, string? deviceId = null) => _main.Post(() =>
    {
        var deviceChanged = deviceId is not null && deviceId != _micOutputDeviceId;
        if (deviceId is not null) _micOutputDeviceId = deviceId;
        if (_micEnabled == enabled && !deviceChanged) return;
        _micEnabled = enabled;
        if (deviceChanged) StopMicOutput();
        RefreshMicRequest();
    });

    /// <summary>Restarts screen capture on the platform's currently selected display.</summary>
    public void RestartCapture() => _main.Post(() =>
    {
        if (!_started || _config.TestPattern || _client is null || _videoPaused) return;
        StopStreaming();
        StartStreamingIfReady();
    });

    public void SetClipboardFromTabletEnabled(bool enabled) => _main.Post(() =>
    {
        _clipboardFromTabletEnabled = enabled;
        if (_client is { } client) SendClipboardStatus(client.SessionId);
    });

    public bool IsClipboardSessionActive(ulong sessionId) =>
        _main.Send(() => _clipboardFromTabletEnabled && _client?.SessionId == sessionId);

    private void SendClipboardStatus(ulong sessionId)
    {
        if (_config.WriteClipboard is null) return;
        _server.SendClipboard(new ControlFrame(ControlMessageType.ClipboardStatus,
            [_clipboardFromTabletEnabled ? (byte)1 : (byte)0]), sessionId);
    }

    // MARK: - Sessions (session queue)

    private void BeginClientSession(ClientRequest request, ulong sessionId, NegotiatedStream stream)
    {
        StopAudioCapture();
        StopMicOutput();
        _tabletWantsAudio = false;
        StopStreaming();
        _client = new ActiveClient(sessionId, request, stream);
        _status = _status with
        {
            ClientIP = request.Ip,
            ActiveDeviceId = request.Identity is { } identity ? DevicePairing.Hex(identity.DeviceId) : null,
            ActiveConnection = request.ConnectionKind,
            Transport = stream.Transport,
            TargetFps = stream.Fps,
            BitrateKbps = stream.BitrateKbps,
            InputState = stream.InputState,
            LocalNetworkBlocked = false,
            TabletClipboard = request.Hello.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.Clipboard),
            SystemAudioActive = false,
            TabletMic = request.Hello.Capabilities.HasFlag(ClientCapabilities.Microphone) ? MicState.Off : null,
        };
        EmitStatus();
        if (stream.Transport == TransportMode.Udp && request.Address is { } address)
        {
            try
            {
                _udpSender.Open(address, request.Hello.UdpPort);
            }
            catch (SocketException e)
            {
                Log.Error($"UDP ke tablet gagal dibuka: {e.Message}");
            }
        }
        SetTarget(new StreamTarget(sessionId, stream.Transport, AudioEnabled: false));
        ApplyInputState(stream.InputState, sessionId);
        SendClipboardStatus(sessionId);
        RefreshMicRequest();
        _videoPaused = false;
        StartStreamingIfReady();
    }

    private void EndClientSession(ulong sessionId)
    {
        if (_client?.SessionId != sessionId) return;
        _client = null;
        _videoPaused = false;
        _tabletWantsAudio = false;
        StopAudioCapture();
        StopMicOutput();
        _status = _status with
        {
            ClientIP = null, ActiveDeviceId = null, ActiveConnection = null, Transport = null, ActualFps = 0, ActualKbps = 0,
            EncodeMs = 0, InputState = InputState.Unavailable, InputLock = InputLockState.Unavailable, TabletClipboard = null,
            SystemAudioActive = false, TabletMic = null,
        };
        EmitStatus();
        SetTarget(null);
        _injector.Reset();
        _injector.SetMode(InjectorMode.Off);
        StopStreaming();
        _udpSender.Close();
    }

    private void StartStreamingIfReady()
    {
        if (_client is not { } client || !_displayOnline || _videoPaused || _source is not null) return;
        var stream = client.Stream;
        IFrameSource? source;
        try
        {
            source = _config.TestPattern
                ? new TestPatternSource(_config.Width, _config.Height, stream.Fps)
                : _platform.CreateScreenCapture(_config.Width, _config.Height, stream.Fps);
        }
        catch (Exception e) when (e is InvalidOperationException or NotSupportedException or System.Runtime.InteropServices.COMException)
        {
            Log.Error($"Rekam layar gagal dimulai: {e.Message}");
            _main.PostAfter(TimeSpan.FromSeconds(1), StartStreamingIfReady);
            return;
        }
        if (source is null) return;
        _generation++;
        var generation = _generation;
        _video.Send(() => CreateEncoder(stream, generation));
        source.Stopped += reason => _main.Post(() => CaptureStopped(generation, reason));
        _source = source;
        _injector.SetTarget(source.Target);
        if (!_config.TestPattern)
        {
            _status = _status with { DisplayDescription = source.Description };
            EmitStatus();
        }
        SetKeepAwake(true);
        try
        {
            source.Start(_video, frame => HandleCaptured(frame, generation));
        }
        catch (Exception e) when (e is InvalidOperationException or NotSupportedException or System.Runtime.InteropServices.COMException)
        {
            Log.Error($"Rekam layar gagal dimulai: {e.Message}");
            CaptureStopped(generation, e.Message);
        }
    }

    private void CaptureStopped(int generation, string reason)
    {
        if (generation != _generation || _source is not { } source) return;
        Log.Warn($"Rekam layar berhenti: {reason}. Dicoba lagi sebentar lagi.");
        _source = null;
        source.Dispose();
        _video.Post(() =>
        {
            _lastFrame?.Dispose();
            _lastFrame = null;
        });
        _main.PostAfter(TimeSpan.FromSeconds(1), StartStreamingIfReady);
    }

    private void StopStreaming()
    {
        _generation++;
        if (_source is { } source)
        {
            _source = null;
            source.Stop();
            source.Dispose();
        }
        _video.Post(() =>
        {
            _videoGeneration = -1;
            _flushTimer?.Cancel();
            _flushRemaining = 0;
            _encoder?.Dispose();
            _encoder = null;
            _lastFrame?.Dispose();
            _lastFrame = null;
        });
        SetKeepAwake(false);
    }

    private void SetTarget(StreamTarget? target)
    {
        lock (_targetLock)
        {
            _target = target;
            _skipUntilKeyframe = false;
            _warnedLocalNetwork = false;
        }
    }

    private void SetVideoPaused(bool paused, ulong sessionId)
    {
        if (_client?.SessionId != sessionId || paused == _videoPaused) return;
        _videoPaused = paused;
        Log.Info(paused
            ? "Tablet tidak menampilkan layar (File & Terminal atau TabMon di latar belakang): video dijeda, sesi tetap tersambung."
            : "Tablet menampilkan layar lagi: video lanjut.");
        if (paused) StopStreaming();
        else StartStreamingIfReady();
    }

    private void SetKeepAwake(bool keepAwake)
    {
        if (_keepAwake == keepAwake) return;
        _keepAwake = keepAwake;
        _platform.SetDisplayKeepAwake(keepAwake);
    }

    // MARK: - Touch input

    /// <summary>What a tablet's touches can do this session. Called on the control queue during the handshake.</summary>
    private InputState InputStateFor(HelloPayload hello)
    {
        if (!_config.InputEnabled || !hello.Capabilities.HasFlag(ClientCapabilities.TouchInput)) return InputState.Unavailable;
        if (_config.TestPattern) return InputState.DryRun;
        return _platform.InputPermitted ? InputState.Active : InputState.NeedsPermission;
    }

    private void ApplyInputState(InputState state, ulong sessionId)
    {
        _status = _status with { InputState = state };
        EmitStatus();
        UpdateInputLockAvailability(sessionId);
        switch (state)
        {
            case InputState.Active:
                _injector.SetMode(InjectorMode.Post);
                Log.Info("Sentuhan aktif: ketuk = klik, tahan = klik kanan, dua jari = scroll, geser tiga jari = Task View/desktop virtual.");
                break;
            case InputState.DryRun:
                _injector.SetMode(InjectorMode.DryRun);
                Log.Info("Sentuhan mode uji: gerakan di tablet hanya dicatat di log ini, tidak dikirim ke sistem.");
                break;
            case InputState.NeedsPermission:
                _injector.SetMode(InjectorMode.Off);
                Log.Warn("Sentuhan tablet belum bisa mengontrol komputer ini di platform ini.");
                break;
            default:
                _injector.SetMode(InjectorMode.Off);
                break;
        }
    }

    /// <summary>
    /// The local keyboard/mouse lock comes with the Windows input layer; until then the tablet is told
    /// it is unavailable, so it never offers a lock nobody could undo.
    /// </summary>
    private void UpdateInputLockAvailability(ulong sessionId)
    {
        if (_client is not { } client || client.SessionId != sessionId || !client.Request.Hello.Capabilities.HasFlag(ClientCapabilities.InputLock)) return;
        _status = _status with { InputLock = InputLockState.Unavailable };
        EmitStatus();
        _server.SendInputLockStatus(InputLockState.Unavailable, InputLockReason.InputUnavailable, sessionId);
    }

    private void SetInputLock(bool locked, ulong sessionId)
    {
        if (_client is not { } client || client.SessionId != sessionId) return;
        if (locked) Log.Warn("Tablet meminta kunci keyboard/mouse, tetapi kunci lokal belum tersedia di host ini: permintaan ditolak.");
        _server.SendInputLockStatus(InputLockState.Unavailable, InputLockReason.InputUnavailable, sessionId);
    }

    private void UpdateAudioEnabled(bool enabled, ulong sessionId)
    {
        if (_client is not { } client || client.SessionId != sessionId) return;
        _tabletWantsAudio = enabled;
        bool allowed;
        lock (_targetLock) allowed = _systemAudioAllowed;
        if (_config.TestPattern || !_platform.SupportsSystemAudio || !allowed)
        {
            StopAudioCapture();
            _server.SendAudioStatus(AudioState.Unavailable, sessionId);
            return;
        }
        if (!enabled)
        {
            StopAudioCapture();
            SetAudioTarget(sessionId, false);
            _status = _status with { SystemAudioActive = false };
            EmitStatus();
            _server.SendAudioStatus(AudioState.Off, sessionId);
            Log.Info("Audio komputer dimatikan oleh tablet.");
            return;
        }
        if (StartAudioCapture(sessionId))
        {
            SetAudioTarget(sessionId, true);
            _status = _status with { SystemAudioActive = true };
            EmitStatus();
            _server.SendAudioStatus(AudioState.Active, sessionId);
        }
        else
        {
            _status = _status with { SystemAudioActive = false };
            EmitStatus();
            _server.SendAudioStatus(AudioState.Unavailable, sessionId);
        }
    }

    private bool StartAudioCapture(ulong sessionId)
    {
        StopAudioCapture();
        IAudioCapture? capture;
        try
        {
            capture = _platform.CreateAudioCapture();
        }
        catch (Exception e)
        {
            Log.Warn($"Audio loopback gagal dibuka: {e.Message}");
            return false;
        }
        if (capture is null)
        {
            Log.Info("Audio sistem tidak tersedia di platform ini.");
            return false;
        }
        lock (_audioLock) _audioEncoder.Reset();
        var generation = ++_audioGeneration;
        capture.Stopped += reason => _main.Post(() => AudioCaptureStopped(generation, sessionId, reason));
        try
        {
            capture.Start((buffer, byteCount, sampleRate, channels, isFloat) =>
                HandleAudioPcm(generation, sessionId, buffer, byteCount, sampleRate, channels, isFloat));
            _audioCapture = capture;
            _audioActive = true;
            Log.Info("Audio komputer aktif → dikirim ke speaker tablet.");
            return true;
        }
        catch (Exception e)
        {
            Log.Warn($"Audio loopback gagal dimulai: {e.Message}");
            capture.Dispose();
            return false;
        }
    }

    private void AudioCaptureStopped(int generation, ulong sessionId, string reason)
    {
        if (generation != _audioGeneration || _audioCapture is null) return;
        Log.Warn($"Audio loopback berhenti ({reason}); mencoba buka ulang.");
        StopAudioCapture();
        if (_client?.SessionId != sessionId || !_tabletWantsAudio) return;
        _main.PostAfter(TimeSpan.FromSeconds(1), () =>
        {
            if (_client?.SessionId == sessionId && _tabletWantsAudio) UpdateAudioEnabled(true, sessionId);
        });
    }

    private void StopAudioCapture()
    {
        _audioGeneration++;
        _audioActive = false;
        if (_audioCapture is { } capture)
        {
            _audioCapture = null;
            capture.Stop();
            capture.Dispose();
        }
        lock (_audioLock) _audioEncoder.Reset();
        lock (_targetLock)
        {
            if (_target is { AudioEnabled: true } t) _target = t with { AudioEnabled = false };
        }
    }

    private void SetAudioTarget(ulong sessionId, bool enabled)
    {
        lock (_targetLock)
        {
            if (_target is { } t && t.SessionId == sessionId) _target = t with { AudioEnabled = enabled };
        }
    }

    private void HandleAudioPcm(int generation, ulong sessionId, byte[] buffer, int byteCount, int sampleRate, int channels, bool isFloat)
    {
        if (generation != _audioGeneration || byteCount <= 0) return;
        StreamTarget? target;
        lock (_targetLock) target = _target;
        if (target is null || target.SessionId != sessionId || !target.AudioEnabled) return;

        lock (_audioLock)
        {
            _audioEncoder.Process(buffer.AsSpan(0, byteCount), sampleRate, channels, isFloat, frame =>
            {
                if (target.Transport == TransportMode.Udp)
                {
                    _udpSender.SendAudio(ImaAdpcmCodec.WrapUdp(frame, target.SessionId));
                }
                else
                {
                    _server.SendTcpAudioFrame(target.SessionId, frame);
                }
            });
        }
    }

    private void RefreshMicRequest()
    {
        if (_client is not { } client || !client.Request.Hello.Capabilities.HasFlag(ClientCapabilities.Microphone))
        {
            StopMicOutput();
            return;
        }
        if (!_micEnabled || !_platform.SupportsMicOutput || _config.TestPattern)
        {
            StopMicOutput();
            _server.SendMicRequest(false, client.SessionId);
            _status = _status with { TabletMic = MicState.Off };
            EmitStatus();
            return;
        }
        if (_micOutput is null)
        {
            try
            {
                var output = _platform.CreateMicOutput(_micOutputDeviceId);
                if (output is null)
                {
                    Log.Warn("Tidak ada perangkat audio output untuk menerima mikrofon tablet.");
                    _server.SendMicRequest(false, client.SessionId);
                    _status = _status with { TabletMic = MicState.Unavailable };
                    EmitStatus();
                    return;
                }
                output.Start();
                _micOutput = output;
                Log.Info($"Mikrofon tablet aktif → diputar ke \"{output.DeviceName}\".");
            }
            catch (Exception e)
            {
                Log.Warn($"Output mikrofon tablet gagal dibuka: {e.Message}");
                StopMicOutput();
                _server.SendMicRequest(false, client.SessionId);
                _status = _status with { TabletMic = MicState.Unavailable };
                EmitStatus();
                return;
            }
        }
        _server.SendMicRequest(true, client.SessionId);
    }

    private void StopMicOutput()
    {
        if (_micOutput is { } output)
        {
            _micOutput = null;
            output.Stop();
            output.Dispose();
        }
    }

    // MARK: - Video (video queue)

    private void CreateEncoder(NegotiatedStream stream, int generation)
    {
        _encoder?.Dispose();
        _encoder = null;
        _streamFps = stream.Fps;
        try
        {
            var encoder = _platform.CreateEncoder(new EncoderSettings(_config.Width, _config.Height, stream.Fps, stream.BitrateKbps), HandleEncoded);
            encoder.ParameterSetsChanged += (sps, pps) => _server.SendVideoConfig(sps, pps);
            encoder.Start();
            _encoder = encoder;
        }
        catch (Exception e) when (e is InvalidOperationException or NotSupportedException or System.Runtime.InteropServices.COMException or System.ComponentModel.Win32Exception)
        {
            Log.Error($"Encoder H.264 gagal dibuat: {e.Message}");
        }
        _videoGeneration = generation;
        _lastFrame?.Dispose();
        _lastFrame = null;
        _refinementsSent = MaxRefinements;
        _keyframePending = false;
        _encodeDeferred = false;
        _keyframeThrottle.Reset();
    }

    private void HandleCaptured(VideoFrame frame, int generation)
    {
        if (generation != _videoGeneration)
        {
            frame.Dispose(); // from a capture that was already stopped
            return;
        }
        _lastFrame?.Dispose();
        _lastFrame = frame;
        _lastCaptureNs = MonotonicClock.NowNs;
        _refinementsSent = 0;
        Encode(frame);
        ScheduleFlush(FlushRepeats);
    }

    /// <summary>
    /// Arms the repeat that pushes the newest frame out of the tablet's decoder if nothing newer is
    /// encoded first. Every capture re-arms it, so during motion it never fires.
    /// </summary>
    private void ScheduleFlush(int repeats)
    {
        _flushRemaining = repeats;
        _flushTimer ??= _video.CreateTimer(FlushTick);
        // A quarter interval of slack so a capture that is merely a little late wins the race.
        _flushTimer.Schedule(TimeSpan.FromTicks(TimeSpan.TicksPerSecond / Math.Max(_streamFps, 1) * 5 / 4));
    }

    private void FlushTick()
    {
        if (_flushRemaining <= 0 || _lastFrame is not { } frame || _encoder is null) return;
        _flushRemaining--;
        Encode(frame);
        if (_flushRemaining > 0) _flushTimer?.Schedule(TimeSpan.FromTicks(TimeSpan.TicksPerSecond / Math.Max(_streamFps, 1)));
    }

    private void Encode(VideoFrame frame)
    {
        if (_encoder is not { } encoder) return;
        if (!_server.VideoPipeHasRoom())
        {
            // Only the newest screen matters: _lastFrame is encoded once the tablet catches up.
            if (!_encodeDeferred) _deferredSinceStats++;
            _encodeDeferred = true;
            return;
        }
        _encodeDeferred = false;
        var now = MonotonicClock.NowNs;
        var ptsUs = now / 1_000;
        if (ptsUs <= _lastPtsUs) ptsUs = _lastPtsUs + 1;
        _lastPtsUs = ptsUs;
        _lastEncodeNs = now;
        encoder.Encode(frame, ptsUs);
    }

    /// <summary>
    /// Forces an IDR (throttled). If the screen is idle, the last frame is re-encoded right away so
    /// the tablet recovers without waiting for the next on-screen change.
    /// </summary>
    private void RequestKeyframe()
    {
        if (_encoder is not { } encoder) return;
        var now = MonotonicClock.NowNs;
        if (!_keyframeThrottle.ShouldAllow(now))
        {
            _keyframePending = true;
            return;
        }
        _keyframePending = false;
        encoder.ForceKeyframe();
        if (_lastFrame is { } frame && unchecked(now - _lastCaptureNs) > 20_000_000)
        {
            Encode(frame);
            ScheduleFlush(FlushRepeats);
        }
    }

    /// <summary>Runs on the video queue after the tablet acknowledged video.</summary>
    private void ResumeDeferredEncode()
    {
        if (!_encodeDeferred || _lastFrame is not { } frame) return;
        Encode(frame);
        if (!_encodeDeferred) ScheduleFlush(FlushRepeats);
    }

    private void Tick()
    {
        _ticks++;
        if (_keyframePending) RequestKeyframe();

        if (_lastFrame is { } frame && _encoder is not null && _refinementsSent < MaxRefinements)
        {
            var now = MonotonicClock.NowNs;
            if (unchecked(now - _lastCaptureNs) >= RefinementDelayNs && unchecked(now - _lastEncodeNs) >= RefinementSpacingNs)
            {
                _refinementsSent++;
                Encode(frame);
                ScheduleFlush(1); // or the sharpest refinement stays inside the decoder
            }
        }

        if (_ticks % StatsEveryTicks != 0 || _encoder is not { } encoder) return;
        var e = encoder.TakeStats();
        var u = _udpSender.TakeStats();
        if (e.Frames == 0 && u.AbortedFrames == 0) return;
        var seconds = StatsEveryTicks * TickInterval.TotalSeconds;
        var fps = e.Frames / seconds;
        var kbps = e.Bytes * 8 / seconds / 1_000;
        var encodeMs = e.Frames > 0 ? e.EncodeLatencyUsTotal / (double)e.Frames / 1_000 : 0;
        var deferred = _deferredSinceStats;
        var idrRequests = _idrRequestsSinceStats;
        _deferredSinceStats = 0;
        _idrRequestsSinceStats = 0;
        Log.Info(string.Create(CultureInfo.InvariantCulture,
            $"Stream: {fps:0} fps, {kbps:0} kbps, {e.Keyframes} keyframe (diminta tablet {idrRequests}, encoder buang {e.Dropped}), encode {encodeMs:0.0} ms, frame gagal kirim {u.AbortedFrames}, menunggu tablet {deferred}"));
        _main.Post(() =>
        {
            if (_client is null) return;
            _status = _status with { ActualFps = (int)Math.Round(fps), ActualKbps = (int)Math.Round(kbps), EncodeMs = encodeMs, AbortedFrames = u.AbortedFrames };
            EmitStatus();
        });
    }

    /// <summary>Runs on the encoder's output thread.</summary>
    private void HandleEncoded(EncodedFrame frame)
    {
        StreamTarget target;
        uint frameSeq;
        lock (_targetLock)
        {
            if (_target is not { } current || (_skipUntilKeyframe && !frame.IsKeyframe)) return;
            target = current;
            _skipUntilKeyframe = false;
            frameSeq = _nextFrameSeq;
            _nextFrameSeq = unchecked(_nextFrameSeq + 1);
        }
        var delivered = target.Transport == TransportMode.Udp
            ? _udpSender.Send(frame.Data, target.SessionId, frameSeq, frame.PtsUs, frame.IsKeyframe)
            : _server.SendTcpVideoFrame(target.SessionId, frameSeq, frame.PtsUs, frame.IsKeyframe, frame.Data);
        if (delivered) return;
        // A missing frame breaks the reference chain: the next frame must be an IDR.
        bool warn;
        lock (_targetLock)
        {
            _skipUntilKeyframe = true;
            warn = target.Transport == TransportMode.Udp && !_warnedLocalNetwork && _udpSender.IsBlockedByLocalNetworkPolicy;
            if (warn) _warnedLocalNetwork = true;
        }
        if (warn)
        {
            Log.Warn(OperatingSystem.IsMacOS()
                ? "macOS memblokir video UDP ke tablet (\"No route to host\"): izinkan Jaringan Lokal untuk aplikasi yang menjalankan tabmon-host. Sementara itu tablet otomatis pindah ke TCP."
                : "Sistem menolak mengirim video UDP ke tablet: periksa firewall atau antivirus. Sementara itu tablet otomatis pindah ke TCP.");
            _main.Post(() =>
            {
                _status = _status with { LocalNetworkBlocked = true };
                EmitStatus();
            });
        }
        _video.Post(() => _keyframePending = true);
    }

    private void ReportFatalError(string message)
    {
        Log.Error(message);
        if (FatalError is { } handler) handler(message);
        else Environment.Exit(1);
    }

    private void EmitStatus() => StatusChanged?.Invoke(_status);

    // MARK: - IControlServerDelegate (control queue)

    public NegotiatedStream Negotiate(ClientRequest request)
    {
        var hello = request.Hello;
        var fps = ProtocolConstants.ValidFps.Contains(hello.Fps) ? hello.Fps : _config.DefaultFps;
        var bitrate = hello.BitrateKbps is >= ProtocolConstants.MinBitrateKbps and <= ProtocolConstants.MaxBitrateKbps
            ? hello.BitrateKbps : _config.DefaultBitrateKbps;
        var transport = !request.ViaTunnel && hello.Transport == TransportMode.Udp && hello.UdpPort != 0 ? TransportMode.Udp : TransportMode.Tcp;
        bool audioAllowed;
        lock (_targetLock) audioAllowed = _systemAudioAllowed;
        var audioState = !_config.TestPattern && audioAllowed && _platform.SupportsSystemAudio && hello.Capabilities.HasFlag(ClientCapabilities.Audio)
            ? AudioState.Off : AudioState.Unavailable;
        return new NegotiatedStream(_config.Width, _config.Height, fps, bitrate, transport, InputStateFor(hello), audioState);
    }

    public void DidAuthenticate(ClientRequest request, ulong sessionId, NegotiatedStream stream) =>
        _main.Post(() => BeginClientSession(request, sessionId, stream));

    public void DidRequestKeyframe(ulong sessionId) => _video.Post(() =>
    {
        _idrRequestsSinceStats++;
        RequestKeyframe();
    });

    public void VideoPipeDrained(ulong sessionId) => _video.Post(ResumeDeferredEncode);

    public void DidRequestParams(ulong sessionId, int fps, int bitrateKbps) => _main.Post(() =>
    {
        if (_client is not { } client || client.SessionId != sessionId) return;
        var fpsChanged = client.Stream.Fps != fps;
        _client = client with { Stream = client.Stream with { Fps = fps, BitrateKbps = bitrateKbps } };
        _status = _status with { TargetFps = fps, BitrateKbps = bitrateKbps };
        EmitStatus();
        var source = _source;
        _video.Post(() =>
        {
            _encoder?.Update(fps, bitrateKbps);
            _streamFps = fps;
        });
        if (fpsChanged) source?.UpdateFps(fps);
    });

    public void DidReceivePointer(ulong sessionId, InputPointerPayload pointer) => _injector.Handle(pointer);

    public void DidReceiveScroll(ulong sessionId, InputScrollPayload scroll) => _injector.Handle(scroll);

    public void DidReceiveSwipe(ulong sessionId, InputSwipePayload swipe) => _injector.Handle(swipe);

    public void DidReceiveSwipeTrack(ulong sessionId, InputSwipeTrackPayload track) => _injector.Handle(track);

    public void DidReceiveMoveRel(ulong sessionId, InputMoveRelPayload moveRel) => _injector.Handle(moveRel);

    public void DidReceiveText(ulong sessionId, InputTextPayload text) => _injector.Handle(text);

    public void DidReceiveKey(ulong sessionId, InputKeyPayload key) => _injector.Handle(key);

    public void DidReceiveHardwareKey(ulong sessionId, InputHardwareKeyPayload key) => _injector.Handle(key);

    public void DidReceiveMouseRel(ulong sessionId, InputMouseRelPayload mouse) => _injector.Handle(mouse);

    public void DidSetAudioEnabled(ulong sessionId, bool enabled) => _main.Post(() => UpdateAudioEnabled(enabled, sessionId));

    public void DidSetInputLock(ulong sessionId, bool locked) => _main.Post(() => SetInputLock(locked, sessionId));

    public void DidReceiveMicFrame(ulong sessionId, byte[] frame)
    {
        if (_client?.SessionId != sessionId || _micOutput is not { } output) return;
        try
        {
            var decoded = MicFrameCodec.Decode(frame);
            output.Enqueue(decoded.Samples, decoded.Seq);
        }
        catch (ProtocolException e)
        {
            Log.Debug($"Mic frame tidak valid diabaikan: {e.Message}");
        }
    }

    public void DidReceiveMicStatus(ulong sessionId, MicState state) => _main.Post(() =>
    {
        if (_client?.SessionId != sessionId) return;
        _status = _status with { TabletMic = state };
        EmitStatus();
    });

    public void DidReceiveCameraFrame(ulong sessionId, CameraFramePayload frame)
    {
    }

    public void DidReceiveCameraStatus(ulong sessionId, CameraStatusPayload status)
    {
    }

    public void DidReceiveRemote(ulong sessionId, ControlFrame frame)
    {
        if (frame.Type == ControlMessageType.SetVideoPaused)
        {
            var paused = frame.Payload.Length > 0 && frame.Payload[0] == 1;
            _main.Post(() => SetVideoPaused(paused, sessionId));
        }
        // Files and terminal come with the remote-access service.
    }

    public void DidReceiveClipboard(ulong sessionId, byte[] payload) => _main.Post(() =>
    {
        if (_config.WriteClipboard is not { } write || !_clipboardFromTabletEnabled ||
            _client?.SessionId != sessionId || payload.Length < 2 || payload[0] != 1) return;

        string text;
        try
        {
            text = StrictUtf8.GetString(payload.AsSpan(1));
        }
        catch (System.Text.DecoderFallbackException)
        {
            Log.Warn("Invalid UTF-8 in tablet clipboard.");
            return;
        }
        write(sessionId, text);
    });

    public void SessionDidEnd(ulong sessionId, string reason) => _main.Post(() => EndClientSession(sessionId));
}
