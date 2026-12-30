using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Threading.Channels;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>What a tablet asked for in HELLO, plus where it connected from.</summary>
public sealed class ClientRequest(HelloPayload hello, IPAddress? address, string ip, bool viaTunnel, HelloIdentity? identity)
{
    public HelloPayload Hello { get; } = hello;
    /// <summary>The tablet's address for UDP video (null over the WebSocket tunnel).</summary>
    public IPAddress? Address { get; } = address;
    public string Ip { get; } = ip;
    public bool ViaTunnel { get; } = viaTunnel;
    /// <summary>Present only for tablets that support remembered pairing (CAP_PAIRING).</summary>
    public HelloIdentity? Identity { get; } = identity;
    /// <summary>Set once authenticated: "USB", "LAN", "VPN", "WSS" or "Internet".</summary>
    public string ConnectionKind { get; set; } = "";
}

/// <summary>What the host grants (sent back in AUTH_OK).</summary>
public sealed record NegotiatedStream(
    int Width, int Height, int Fps, int BitrateKbps, TransportMode Transport,
    InputState InputState = InputState.Unavailable, AudioState AudioState = AudioState.Unavailable);

/// <summary>All calls arrive on the control server's queue.</summary>
public interface IControlServerDelegate
{
    NegotiatedStream Negotiate(ClientRequest request);
    void DidAuthenticate(ClientRequest request, ulong sessionId, NegotiatedStream stream);
    void DidRequestKeyframe(ulong sessionId);
    void DidRequestParams(ulong sessionId, int fps, int bitrateKbps);
    void DidReceivePointer(ulong sessionId, InputPointerPayload pointer);
    void DidReceiveScroll(ulong sessionId, InputScrollPayload scroll);
    void DidReceiveSwipe(ulong sessionId, InputSwipePayload swipe);
    void DidReceiveSwipeTrack(ulong sessionId, InputSwipeTrackPayload track);
    void DidReceiveMoveRel(ulong sessionId, InputMoveRelPayload moveRel);
    void DidReceiveText(ulong sessionId, InputTextPayload text);
    void DidReceiveKey(ulong sessionId, InputKeyPayload key);
    void DidReceiveHardwareKey(ulong sessionId, InputHardwareKeyPayload key);
    void DidReceiveMouseRel(ulong sessionId, InputMouseRelPayload mouse);
    void DidSetAudioEnabled(ulong sessionId, bool enabled);
    void DidSetInputLock(ulong sessionId, bool locked);
    void DidReceiveMicFrame(ulong sessionId, byte[] frame);
    void DidReceiveMicStatus(ulong sessionId, MicState state);
    void DidReceiveCameraFrame(ulong sessionId, CameraFramePayload frame);
    void DidReceiveCameraStatus(ulong sessionId, CameraStatusPayload status);
    /// <summary>File, terminal and video-pause messages from a tablet that declared RemoteAccess.</summary>
    void DidReceiveRemote(ulong sessionId, ControlFrame frame);
    /// <summary>What a tablet that declared Clipboard copied (a clipboardData payload).</summary>
    void DidReceiveClipboard(ulong sessionId, byte[] payload);
    void SessionDidEnd(ulong sessionId, string reason);
    /// <summary>The tablet acknowledged TCP video, so a frame held back by VideoPipeHasRoom may go now.</summary>
    void VideoPipeDrained(ulong sessionId);
}

/// <summary>
/// TCP control channel: PIN challenge-response, one active tablet, heartbeats, IDR / parameter
/// requests, touch input, and (fallback mode) whole video frames. Optional loopback WebSocket
/// listener for the Cloudflare tunnel.
/// </summary>
public sealed class ControlServer : IDisposable
{
    private static readonly HashSet<ControlMessageType> FromClient =
    [
        ControlMessageType.Hello, ControlMessageType.AuthProof, ControlMessageType.RequestIdr, ControlMessageType.UpdateParams,
        ControlMessageType.Ping, ControlMessageType.Pong, ControlMessageType.Disconnect,
        ControlMessageType.InputPointer, ControlMessageType.InputScroll, ControlMessageType.InputSwipe, ControlMessageType.InputMoveRel,
        ControlMessageType.InputText, ControlMessageType.InputKey, ControlMessageType.InputHardwareKey, ControlMessageType.InputMouseRel,
        ControlMessageType.SetAudio, ControlMessageType.SetInputLock, ControlMessageType.InputSwipeTrack, ControlMessageType.MicFrame,
        ControlMessageType.MicStatus, ControlMessageType.VideoAck, ControlMessageType.CameraFrame, ControlMessageType.CameraStatus,
        ControlMessageType.FileRequest, ControlMessageType.FileChunk, ControlMessageType.FileAck, ControlMessageType.TerminalData,
        ControlMessageType.TerminalControl, ControlMessageType.SetVideoPaused, ControlMessageType.ClipboardData,
    ];

    private readonly RemotePolicy _policy;
    private readonly RemotePolicy _loopbackPolicy = RemotePolicy.ForLoopbackTcp();
    private readonly RemotePolicy _tunnelPolicy = RemotePolicy.ForMode(remote: true);
    private readonly string _pin;
    private readonly Dictionary<ClientConnection, bool> _connections = new(ReferenceEqualityComparer.Instance);
    private readonly AuthRateLimiter _rateLimiter;
    private readonly AuthRateLimiter _tunnelRateLimiter;
    private readonly IdrThrottle _idrThrottle = new();
    private readonly Lock _activeLock = new();
    private readonly CancellationTokenSource _stopping = new();
    private readonly HostInputFeatures _extraInputFeatures;
    private TcpListener? _listener;
    private TcpListener? _wsListener;
    private QueueTimer? _heartbeat;
    private ClientConnection? _active;
    private ClientConnection? _activeSnapshot;

    public ControlServer(
        ushort port, string pin, string serviceName, bool remoteMode = false, ushort? tunnelPort = null,
        PairedDeviceStore? pairing = null, HostInputFeatures extraInputFeatures = HostInputFeatures.None)
    {
        if (tunnelPort is not null && !TunnelConfig.IsValidTunnelSecret(pin))
        {
            throw new ArgumentException("Tunnel mode requires a 12-128 char passphrase", nameof(pin));
        }
        Port = port;
        TunnelPort = tunnelPort;
        _pin = pin;
        ServiceName = serviceName;
        Pairing = pairing;
        _extraInputFeatures = extraInputFeatures;
        _policy = RemotePolicy.ForMode(remoteMode);
        _rateLimiter = new AuthRateLimiter(_policy.AuthMaxFailures, cooldownMs: _policy.AuthCooldownMs);
        _tunnelRateLimiter = new AuthRateLimiter(_tunnelPolicy.AuthMaxFailures, cooldownMs: _tunnelPolicy.AuthCooldownMs);
    }

    public ushort Port { get; private set; }
    public ushort? TunnelPort { get; private set; }
    public string ServiceName { get; }
    /// <summary>Remembered tablets; null disables pairing (PIN-only, like older hosts).</summary>
    public PairedDeviceStore? Pairing { get; }
    public IControlServerDelegate? Delegate { get; set; }
    public SerialQueue Queue { get; } = new("tabmon.control", ThreadPriority.AboveNormal);

    /// <summary>Called if a listener stops on an error.</summary>
    public event Action<string>? FatalError;

    public void Start()
    {
        var listener = new TcpListener(IPAddress.IPv6Any, Port);
        listener.Server.DualMode = true;
        if (!OperatingSystem.IsWindows()) listener.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        listener.Start(16);
        Port = (ushort)((IPEndPoint)listener.LocalEndpoint).Port;
        _listener = listener;
        Log.Info($"Control server siap di port {Port}");
        _ = AcceptLoop(listener, isWebSocket: false);

        if (TunnelPort is { } wsPort)
        {
            var ws = new TcpListener(IPAddress.Loopback, wsPort);
            ws.Start(8);
            TunnelPort = (ushort)((IPEndPoint)ws.LocalEndpoint).Port;
            _wsListener = ws;
            Log.Info($"WebSocket tunnel listener siap di 127.0.0.1:{TunnelPort} (loopback saja, tanpa Bonjour)");
            _ = AcceptLoop(ws, isWebSocket: true);
        }

        _heartbeat = Queue.CreateTimer(CheckTimeouts);
        _heartbeat.Schedule(TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(1));
    }

    public void Stop()
    {
        try
        {
            Queue.Send(() =>
            {
                if (_active is { } active) Send(new ControlFrame(ControlMessageType.Disconnect), active);
                foreach (var client in _connections.Keys.ToList()) Close(client, "host berhenti", notify: false, flush: true);
                _heartbeat?.Cancel();
                _heartbeat = null;
            });
        }
        catch (TimeoutException)
        {
        }
        _stopping.Cancel();
        _listener?.Stop();
        _wsListener?.Stop();
        _listener = null;
        _wsListener = null;
    }

    public void Dispose()
    {
        Stop();
        Queue.Dispose();
        _stopping.Dispose();
    }

    // MARK: - Sending (any thread)

    /// <summary>Sends SPS/PPS (raw NAL, no start code) to the active tablet.</summary>
    public void SendVideoConfig(byte[] sps, byte[] pps) => Queue.Post(() =>
    {
        if (_active is { } active) Send(new ControlFrame(ControlMessageType.VideoConfig, new VideoConfigPayload(sps, pps).Encode()), active);
    });

    /// <summary>Tells the tablet whether its touches now reach the host (only tablets that asked for touch).</summary>
    public void SendInputStatus(InputState state, ulong sessionId) =>
        SendIf(sessionId, c => c.Capabilities.HasFlag(ClientCapabilities.TouchInput), new ControlFrame(ControlMessageType.InputStatus, StatePayload.Encode((byte)state)));

    /// <summary>Prompts the tablet to open its virtual keyboard compose bar.</summary>
    public void SendShowKeyboard(ulong sessionId) =>
        SendIf(sessionId, c => c.Capabilities.HasFlag(ClientCapabilities.TouchInput), new ControlFrame(ControlMessageType.ShowKeyboard));

    public void SendAudioStatus(AudioState state, ulong sessionId) =>
        SendIf(sessionId, c => c.Capabilities.HasFlag(ClientCapabilities.Audio), new ControlFrame(ControlMessageType.AudioStatus, StatePayload.Encode((byte)state)));

    public void SendMicRequest(bool enabled, ulong sessionId) =>
        SendIf(sessionId, c => c.Capabilities.HasFlag(ClientCapabilities.Microphone), new ControlFrame(ControlMessageType.MicRequest, TogglePayload.Encode(enabled)));

    public void SendCameraRequest(CameraRequestPayload request, ulong sessionId) =>
        SendIf(sessionId, c => c.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.Camera), new ControlFrame(ControlMessageType.CameraRequest, request.Encode()));

    public void SendRemote(ControlFrame frame, ulong sessionId) =>
        SendIf(sessionId, c => c.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.RemoteAccess), frame);

    public void SendClipboard(ControlFrame frame, ulong sessionId) =>
        SendIf(sessionId, c => c.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.Clipboard), frame);

    public void SendInputLockStatus(InputLockState state, InputLockReason reason, ulong sessionId) =>
        SendIf(sessionId, c => c.Capabilities.HasFlag(ClientCapabilities.InputLock),
            new ControlFrame(ControlMessageType.InputLockStatus, new InputLockStatusPayload(state, reason).Encode()));

    private void SendIf(ulong sessionId, Func<ClientConnection, bool> allowed, ControlFrame frame) => Queue.Post(() =>
    {
        if (_active is { } active && active.SessionId == sessionId && allowed(active)) Send(frame, active);
    });

    /// <summary>TCP fallback audio. Drops the 20 ms frame cleanly when inflight exceeds the bounded limit.</summary>
    public bool SendTcpAudioFrame(ulong sessionId, byte[] frame)
    {
        var client = ActiveSnapshot;
        if (client is null || client.SessionId != sessionId || !client.Capabilities.HasFlag(ClientCapabilities.Audio)) return false;
        var bytes = ControlFrame.EncodeFrame(ControlMessageType.TcpAudioFrame, frame);
        if (!client.Reserve(bytes.Length, EffectivePolicy(client).MaxTcpAudioInflightBytes)) return false;
        client.Enqueue(bytes, () => client.Release(bytes.Length));
        return true;
    }

    /// <summary>
    /// TCP fallback video, from the encoder's output thread. False when the frame was dropped because
    /// older frames are still queued (the caller then forces a keyframe).
    /// </summary>
    public bool SendTcpVideoFrame(ulong sessionId, uint frameSeq, ulong ptsUs, bool isKeyframe, byte[] data)
    {
        var client = ActiveSnapshot;
        if (client is null || client.SessionId != sessionId) return false;
        var bytes = TcpVideoFrameHeader.EncodeControlFrame(frameSeq, isKeyframe, ptsUs, data);
        if (!client.ReserveVideo(bytes.Length, frameSeq, EffectivePolicy(client).MaxTcpInflightBytes, MonotonicClock.NowNs)) return false;
        client.Enqueue(bytes, () => client.Release(bytes.Length));
        return true;
    }

    /// <summary>
    /// Whether the encoder should make a new frame now. False only while a tablet that acknowledges TCP
    /// video still has about a round trip's worth on its way.
    /// </summary>
    public bool VideoPipeHasRoom() => ActiveSnapshot?.VideoHasRoom(MonotonicClock.NowNs) ?? true;

    private ClientConnection? ActiveSnapshot
    {
        get
        {
            lock (_activeLock) return _activeSnapshot;
        }
    }

    private RemotePolicy EffectivePolicy(ClientConnection client)
    {
        if (client.IsWebSocket) return _tunnelPolicy;
        if (AddressClassifier.IsLoopbackHost(client.Ip)) return _loopbackPolicy;
        return _policy;
    }

    // MARK: - Connections

    private async Task AcceptLoop(TcpListener listener, bool isWebSocket)
    {
        while (!_stopping.IsCancellationRequested)
        {
            Socket socket;
            try
            {
                socket = await listener.AcceptSocketAsync(_stopping.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (ObjectDisposedException)
            {
                return;
            }
            catch (SocketException e)
            {
                if (_stopping.IsCancellationRequested) return;
                FatalError?.Invoke($"Control server gagal: {e.Message}");
                return;
            }
            socket.NoDelay = true;
            _ = AcceptConnection(socket, isWebSocket);
        }
    }

    private async Task AcceptConnection(Socket socket, bool isWebSocket)
    {
        var remote = socket.RemoteEndPoint as IPEndPoint;
        var address = remote?.Address is { } a && a.IsIPv4MappedToIPv6 ? a.MapToIPv4() : remote?.Address;
        ClientTransport transport;
        if (isWebSocket)
        {
            var ws = await WebSocketHandshake.AcceptAsync(socket, _stopping.Token).ConfigureAwait(false);
            if (ws is null)
            {
                socket.Dispose();
                return;
            }
            transport = new WebSocketClientTransport(ws, socket);
        }
        else
        {
            transport = new TcpClientTransport(socket);
        }
        var ip = isWebSocket ? "tunnel" : address?.ToString() ?? "?";
        Queue.Post(() =>
        {
            var client = new ClientConnection(transport, isWebSocket ? null : address, ip, isWebSocket);
            _connections[client] = true;
            Log.Info($"Tablet terhubung dari {client.Ip}{(isWebSocket ? " (WSS tunnel)" : "")}, menunggu autentikasi…");
            _ = ReceiveLoop(client);
        });
    }

    private async Task ReceiveLoop(ClientConnection client)
    {
        var buffer = new byte[65_536];
        string reason;
        try
        {
            while (true)
            {
                var n = await client.Transport.ReceiveAsync(buffer, _stopping.Token).ConfigureAwait(false);
                if (n == 0)
                {
                    reason = "tablet menutup koneksi";
                    break;
                }
                var chunk = buffer.AsSpan(0, n).ToArray();
                Queue.Post(() => OnData(client, chunk));
            }
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch (Exception e) when (e is SocketException or IOException or WebSocketException or ObjectDisposedException)
        {
            reason = $"error jaringan: {e.Message}";
        }
        Queue.Post(() => Close(client, reason));
    }

    private void OnData(ClientConnection client, byte[] chunk)
    {
        if (client.Closed) return;
        if (client.IsWebSocket && client.Buffer.Count + chunk.Length > TunnelConfig.MaxWebSocketMessageBytes)
        {
            Log.Warn($"Menutup koneksi WS {client.Ip}: buffer melewati batas 2 MB.");
            Close(client, "pesan terlalu besar");
            return;
        }
        client.Buffer.Append(chunk);
        client.LastInboundNs = MonotonicClock.NowNs;
        Process(client);
    }

    private void Process(ClientConnection client)
    {
        try
        {
            while (!client.Closed)
            {
                // Reject host→client message types before buffering anything for them.
                if (client.Buffer.Count >= 4 && WireEnums.IsDefined((ControlMessageType)client.Buffer[3])
                    && !FromClient.Contains((ControlMessageType)client.Buffer[3]))
                {
                    throw ProtocolException.Invalid($"type {(ControlMessageType)client.Buffer[3]} tidak boleh dari tablet");
                }
                var decoded = ControlFrame.Decode(client.Buffer.Span);
                if (decoded is null) return;
                client.Buffer.Consume(decoded.Value.BytesConsumed);
                Handle(decoded.Value.Frame, client);
            }
        }
        catch (ProtocolException e) when (e.Kind == ProtocolErrorKind.UnsupportedVersion)
        {
            Log.Warn($"Tablet {client.Ip} memakai protokol v{e.Detail}; host memakai v{ProtocolConstants.Version}.");
            Fail(client, AuthFailReason.BadVersion);
        }
        catch (ProtocolException e)
        {
            Log.Warn($"Pesan tidak valid dari {client.Ip}: {e.Message}");
            Close(client, "pesan tidak valid");
        }
    }

    private void Handle(ControlFrame frame, ClientConnection client)
    {
        var limiter = client.IsWebSocket ? _tunnelRateLimiter : _rateLimiter;
        var policy = client.IsWebSocket ? _tunnelPolicy : _policy;
        var del = Delegate;
        switch (client.State)
        {
            case ClientState.AwaitingHello when frame.Type == ControlMessageType.Hello:
            {
                var hello = HelloPayload.Decode(frame.Payload);
                if (limiter.IsBlocked(client.Ip, MonotonicClock.NowMs))
                {
                    Log.Warn($"Tablet {client.Ip} diblokir sementara (terlalu banyak kunci salah).");
                    Fail(client, AuthFailReason.RateLimited);
                    return;
                }
                // Another live tablet keeps the slot. The same address reconnecting (Wi-Fi blip, app
                // restart) may take over at once; it still has to prove the secret.
                if (_active is { } current && !ReferenceEquals(current, client) && current.Ip != client.Ip
                    && unchecked(MonotonicClock.NowNs - current.LastInboundNs) < policy.StaleAfterNs)
                {
                    Log.Warn($"Menolak {client.Ip}: sudah ada tablet aktif ({current.Ip}).");
                    Fail(client, AuthFailReason.Busy);
                    return;
                }
                var nonce = PairingCrypto.GenerateNonce32();
                var identity = Pairing is not null && hello.Capabilities.HasFlag(ClientCapabilities.Pairing)
                    ? HelloIdentity.Decode(frame.Payload) : null;
                client.State = ClientState.AwaitingProof;
                client.Nonce = nonce;
                client.Request = new ClientRequest(hello, client.Address, client.Ip, client.IsWebSocket, identity);
                if (identity is not null && Pairing is { } store)
                {
                    var challenge = new PairingChallenge(nonce, store.KeyFor(identity.DeviceId) is not null, store.HostId);
                    Send(new ControlFrame(ControlMessageType.Challenge, challenge.Encode()), client);
                }
                else
                {
                    Send(new ControlFrame(ControlMessageType.Challenge, nonce), client);
                }
                return;
            }

            case ClientState.AwaitingProof when frame.Type == ControlMessageType.AuthProof:
            {
                var nonce = client.Nonce!;
                var request = client.Request!;
                PairingStatus? pairingStatus = null;
                if (request.Identity is { } identity && Pairing is { } store)
                {
                    if (store.KeyFor(identity.DeviceId) is { } key && DevicePairing.VerifyProof(key, nonce, frame.Payload))
                    {
                        pairingStatus = PairingStatus.Paired;
                    }
                    else if (PairingCrypto.VerifyProof(_pin, nonce, frame.Payload))
                    {
                        if (store.AutoApprove)
                        {
                            var derived = DevicePairing.DeriveDeviceKey(_pin, nonce, identity.DeviceId, store.HostId);
                            store.Remember(identity.DeviceId, identity.Name, derived);
                            Log.Info($"Perangkat baru disimpan: {identity.Name}.");
                            pairingStatus = PairingStatus.NewlyPaired;
                        }
                        else
                        {
                            pairingStatus = PairingStatus.NotSaved;
                        }
                    }
                    if (pairingStatus is null)
                    {
                        limiter.RecordFailure(client.Ip, MonotonicClock.NowMs);
                        Log.Warn($"Kunci pairing salah dari {client.Ip} ({identity.Name}).");
                        Fail(client, AuthFailReason.BadPin);
                        return;
                    }
                }
                else if (!PairingCrypto.VerifyProof(_pin, nonce, frame.Payload))
                {
                    limiter.RecordFailure(client.Ip, MonotonicClock.NowMs);
                    Log.Warn($"Kunci pairing salah dari {client.Ip}.");
                    Fail(client, AuthFailReason.BadPin);
                    return;
                }
                request.ConnectionKind = NetworkInfo.ConnectionKind(client.Ip, client.IsWebSocket);
                limiter.RecordSuccess(client.Ip);
                if (_active is { } previous && !ReferenceEquals(previous, client)) Close(previous, "digantikan koneksi baru");
                if (del is null)
                {
                    Close(client, "host belum siap");
                    return;
                }
                var stream = del.Negotiate(request);
                var sessionId = PairingCrypto.GenerateSessionId();
                client.State = ClientState.Authenticated;
                client.SessionId = sessionId;
                client.Capabilities = request.Hello.Capabilities;
                client.CapabilitiesExt = request.Hello.CapabilitiesExt;
                client.DeviceIdHex = request.Identity is { } id ? DevicePairing.Hex(id.DeviceId) : null;
                SetActive(client);
                _idrThrottle.Reset();
                var ok = new AuthOkPayload(sessionId, (ushort)stream.Width, (ushort)stream.Height, (byte)stream.Fps, stream.Transport,
                    stream.InputState, stream.AudioState).Encode();
                if (pairingStatus is { } status && Pairing is { } pairing)
                {
                    ok = [.. ok, .. new AuthOkPairing(status, pairing.HostId, ServiceName).Encode()];
                }
                Send(new ControlFrame(ControlMessageType.AuthOk, ok), client);
                var features = HostInputFeatures.None;
                const ClientCapabilities newInput = ClientCapabilities.SwipeTracking | ClientCapabilities.HardwareKeyboard | ClientCapabilities.MouseRelative;
                if ((client.Capabilities & newInput) != 0)
                {
                    // Only now may the tablet stream swipes or physical keys: it holds them back from
                    // hosts that never say so.
                    features |= HostInputFeatures.SwipeTracking | HostInputFeatures.HardwareKeyboard | HostInputFeatures.MouseRelative;
                }
                // Every tablet that declares one of these also reads inputFeatures (the microphone came
                // after it); older ones keep unknown bits and never acknowledge video.
                if ((client.Capabilities & (newInput | ClientCapabilities.Microphone)) != 0)
                {
                    features |= HostInputFeatures.VideoAck | _extraInputFeatures;
                }
                if (features != HostInputFeatures.None)
                {
                    Send(new ControlFrame(ControlMessageType.InputFeatures, new InputFeaturesPayload(features).Encode()), client);
                }
                if (request.Identity is { } seen && pairingStatus != PairingStatus.NotSaved)
                {
                    Pairing?.MarkSeen(seen.DeviceId, $"{request.ConnectionKind} · {(stream.Transport == TransportMode.Udp ? "UDP" : "TCP")}");
                }
                Log.Info($"Tablet {client.Ip} terautentikasi: {stream.Width}x{stream.Height} @ {stream.Fps} fps, {stream.BitrateKbps} kbps, {(stream.Transport == TransportMode.Udp ? "UDP" : "TCP")}");
                del.DidAuthenticate(request, sessionId, stream);
                return;
            }

            case ClientState.Authenticated:
                HandleAuthenticated(frame, client, del);
                return;
        }
        if (frame.Type == ControlMessageType.Disconnect)
        {
            Close(client, "tablet memutuskan koneksi");
            return;
        }
        throw ProtocolException.Invalid($"{frame.Type} tidak sah pada tahap ini");
    }

    private void HandleAuthenticated(ControlFrame frame, ClientConnection client, IControlServerDelegate? del)
    {
        var sessionId = client.SessionId!.Value;
        var caps = client.Capabilities;
        var touch = caps.HasFlag(ClientCapabilities.TouchInput);
        var p = frame.Payload;
        switch (frame.Type)
        {
            case ControlMessageType.RequestIdr:
                RequestIdrPayload.Decode(p);
                if (_idrThrottle.ShouldAllow(MonotonicClock.NowNs)) del?.DidRequestKeyframe(sessionId);
                break;
            case ControlMessageType.UpdateParams:
                var parameters = UpdateParamsPayload.Decode(p).Validated();
                del?.DidRequestParams(sessionId, parameters.Fps, parameters.BitrateKbps);
                break;
            case ControlMessageType.InputPointer:
                var pointer = InputPointerPayload.Decode(p);
                if (touch) del?.DidReceivePointer(sessionId, pointer);
                break;
            case ControlMessageType.InputScroll:
                var scroll = InputScrollPayload.Decode(p);
                if (touch) del?.DidReceiveScroll(sessionId, scroll);
                break;
            case ControlMessageType.InputSwipe:
                var swipe = InputSwipePayload.Decode(p);
                if (touch) del?.DidReceiveSwipe(sessionId, swipe);
                break;
            case ControlMessageType.InputSwipeTrack:
                var track = InputSwipeTrackPayload.Decode(p);
                if (touch) del?.DidReceiveSwipeTrack(sessionId, track);
                break;
            case ControlMessageType.InputMoveRel:
                var moveRel = InputMoveRelPayload.Decode(p);
                if (touch) del?.DidReceiveMoveRel(sessionId, moveRel);
                break;
            case ControlMessageType.InputText:
                var text = InputTextPayload.Decode(p);
                if (touch) del?.DidReceiveText(sessionId, text);
                break;
            case ControlMessageType.InputKey:
                var key = InputKeyPayload.Decode(p);
                if (touch) del?.DidReceiveKey(sessionId, key);
                break;
            case ControlMessageType.InputHardwareKey:
                var hardwareKey = InputHardwareKeyPayload.Decode(p);
                if (touch && caps.HasFlag(ClientCapabilities.HardwareKeyboard)) del?.DidReceiveHardwareKey(sessionId, hardwareKey);
                break;
            case ControlMessageType.InputMouseRel:
                var mouse = InputMouseRelPayload.Decode(p);
                if (touch && caps.HasFlag(ClientCapabilities.MouseRelative)) del?.DidReceiveMouseRel(sessionId, mouse);
                break;
            case ControlMessageType.SetAudio:
                var audioOn = TogglePayload.Decode(p, "setAudio");
                if (caps.HasFlag(ClientCapabilities.Audio)) del?.DidSetAudioEnabled(sessionId, audioOn);
                break;
            case ControlMessageType.SetInputLock:
                var locked = TogglePayload.Decode(p, "setInputLock");
                if (caps.HasFlag(ClientCapabilities.InputLock)) del?.DidSetInputLock(sessionId, locked);
                break;
            case ControlMessageType.MicFrame:
                if (caps.HasFlag(ClientCapabilities.Microphone)) del?.DidReceiveMicFrame(sessionId, p);
                break;
            case ControlMessageType.MicStatus:
                var micState = MediaEnums.ToMicState(StatePayload.Decode(p));
                if (caps.HasFlag(ClientCapabilities.Microphone)) del?.DidReceiveMicStatus(sessionId, micState);
                break;
            case ControlMessageType.CameraFrame:
                if (client.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.Camera)) del?.DidReceiveCameraFrame(sessionId, CameraFramePayload.Decode(p));
                break;
            case ControlMessageType.CameraStatus:
                var cameraStatus = CameraStatusPayload.Decode(p);
                if (client.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.Camera)) del?.DidReceiveCameraStatus(sessionId, cameraStatus);
                break;
            case ControlMessageType.FileRequest or ControlMessageType.FileChunk or ControlMessageType.FileAck
                or ControlMessageType.TerminalData or ControlMessageType.TerminalControl or ControlMessageType.SetVideoPaused:
                if (client.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.RemoteAccess)) del?.DidReceiveRemote(sessionId, frame);
                break;
            case ControlMessageType.ClipboardData:
                if (client.CapabilitiesExt.HasFlag(ClientCapabilitiesExt.Clipboard)) del?.DidReceiveClipboard(sessionId, p);
                break;
            case ControlMessageType.VideoAck:
                var ack = VideoAckPayload.Decode(p);
                if (client.AckVideo(ack.FrameSeq, MonotonicClock.NowNs)) del?.VideoPipeDrained(sessionId);
                break;
            case ControlMessageType.Ping:
                Send(new ControlFrame(ControlMessageType.Pong, p), client);
                break;
            case ControlMessageType.Pong:
                break;
            case ControlMessageType.Disconnect:
                Close(client, "tablet memutuskan koneksi");
                break;
            default:
                throw ProtocolException.Invalid($"{frame.Type} tidak sah pada tahap ini");
        }
    }

    private static void Send(ControlFrame frame, ClientConnection client) => client.Enqueue(frame.Encode(), null);

    private void Fail(ClientConnection client, AuthFailReason reason)
    {
        client.State = ClientState.Rejected;
        client.Enqueue(ControlFrame.EncodeFrame(ControlMessageType.AuthFail, [(byte)reason]),
            () => Queue.PostAfter(TimeSpan.FromMilliseconds(200), () => Close(client, "autentikasi ditolak")));
    }

    private void Close(ClientConnection client, string reason, bool notify = true, bool flush = false)
    {
        if (client.Closed) return;
        client.Closed = true;
        client.Shutdown(flush);
        _connections.Remove(client);
        if (ReferenceEquals(_active, client))
        {
            SetActive(null);
            Log.Info($"Sesi tablet {client.Ip} berakhir: {reason}");
            if (notify && client.SessionId is { } sessionId) Delegate?.SessionDidEnd(sessionId, reason);
        }
    }

    /// <summary>Drops the live session of a device that was just removed from the remembered list.</summary>
    public void Revoke(string deviceIdHex) => Queue.Post(() =>
    {
        if (_active is { DeviceIdHex: { } id } active && id == deviceIdHex) Close(active, "perangkat dihapus dari daftar");
    });

    private void SetActive(ClientConnection? client)
    {
        _active = client;
        lock (_activeLock) _activeSnapshot = client;
    }

    private void CheckTimeouts()
    {
        var now = MonotonicClock.NowNs;
        foreach (var client in _connections.Keys.ToList())
        {
            var policy = client.IsWebSocket ? _tunnelPolicy : _policy;
            var seconds = policy.StaleAfterNs / 1_000_000_000;
            if (ReferenceEquals(client, _active))
            {
                if (unchecked(now - client.LastInboundNs) > policy.StaleAfterNs) Close(client, $"timeout (tidak ada heartbeat {seconds} detik)");
            }
            else if (unchecked(now - client.CreatedNs) > policy.HandshakeTimeoutNs)
            {
                Close(client, "handshake timeout");
            }
        }
    }
}

internal enum ClientState
{
    AwaitingHello,
    AwaitingProof,
    Authenticated,
    Rejected,
}

/// <summary>One tablet connection: receive buffer, state, and a write queue with in-flight accounting.</summary>
internal sealed class ClientConnection
{
    private readonly Channel<(byte[] Bytes, Action? Done)> _outbox =
        Channel.CreateUnbounded<(byte[] Bytes, Action? Done)>(new UnboundedChannelOptions { SingleReader = true });
    private readonly Lock _inflightLock = new();
    private readonly VideoPacer _pacer = new();
    private int _inflightBytes;
    /// <summary>Set by the first videoAck: from then on TCP video is paced by the pacer.</summary>
    private bool _acksVideo;

    public ClientConnection(ClientTransport transport, IPAddress? address, string ip, bool isWebSocket)
    {
        Transport = transport;
        Address = address;
        Ip = ip;
        IsWebSocket = isWebSocket;
        _ = WriteLoop();
    }

    public ClientTransport Transport { get; }
    public IPAddress? Address { get; }
    public string Ip { get; }
    public bool IsWebSocket { get; }
    public ulong CreatedNs { get; } = MonotonicClock.NowNs;
    public ClientState State { get; set; } = ClientState.AwaitingHello;
    public byte[]? Nonce { get; set; }
    public ClientRequest? Request { get; set; }
    public ulong? SessionId { get; set; }
    public ClientCapabilities Capabilities { get; set; }
    public ClientCapabilitiesExt CapabilitiesExt { get; set; }
    public string? DeviceIdHex { get; set; }
    public ByteBuffer Buffer { get; } = new();
    public ulong LastInboundNs { get; set; } = MonotonicClock.NowNs;
    public bool Closed { get; set; }

    public void Enqueue(byte[] bytes, Action? done)
    {
        if (!_outbox.Writer.TryWrite((bytes, done))) done?.Invoke();
    }

    private async Task WriteLoop()
    {
        var failed = false;
        await foreach (var (bytes, done) in _outbox.Reader.ReadAllAsync().ConfigureAwait(false))
        {
            if (!failed)
            {
                try
                {
                    await Transport.SendAsync(bytes).ConfigureAwait(false);
                }
                catch (Exception e) when (e is SocketException or IOException or WebSocketException or ObjectDisposedException or OperationCanceledException)
                {
                    failed = true;
                    Transport.Abort();
                }
            }
            done?.Invoke();
        }
        if (_flushOnClose) Transport.Abort();
    }

    private volatile bool _flushOnClose;

    /// <summary>Stops the connection. With flush, queued bytes (a DISCONNECT) are written first.</summary>
    public void Shutdown(bool flush)
    {
        _flushOnClose = flush;
        _outbox.Writer.TryComplete();
        if (!flush) Transport.Abort();
    }

    /// <summary>An empty pipe always accepts one frame (even a large keyframe); otherwise stay under the limit.</summary>
    public bool Reserve(int bytes, int limit)
    {
        lock (_inflightLock)
        {
            if (_inflightBytes != 0 && _inflightBytes + bytes > limit) return false;
            _inflightBytes += bytes;
            return true;
        }
    }

    /// <summary>
    /// TCP video. Until the tablet acknowledges frames this is Reserve; after, the frame counts against
    /// what the tablet has not received yet (still released from inflight once the socket took it).
    /// </summary>
    public bool ReserveVideo(int bytes, uint frameSeq, int limit, ulong nowNs)
    {
        lock (_inflightLock)
        {
            if (_acksVideo)
            {
                if (!_pacer.Accepts(bytes)) return false;
                _pacer.NoteSent(frameSeq, bytes, nowNs);
            }
            else if (_inflightBytes != 0 && _inflightBytes + bytes > limit)
            {
                return false;
            }
            _inflightBytes += bytes;
            return true;
        }
    }

    public bool VideoHasRoom(ulong nowNs)
    {
        lock (_inflightLock) return !_acksVideo || _pacer.HasRoom(nowNs);
    }

    /// <summary>Returns whether the acknowledgement freed a frame.</summary>
    public bool AckVideo(uint frameSeq, ulong nowNs)
    {
        lock (_inflightLock)
        {
            _acksVideo = true;
            return _pacer.Ack(frameSeq, nowNs);
        }
    }

    public void Release(int bytes)
    {
        lock (_inflightLock) _inflightBytes = Math.Max(0, _inflightBytes - bytes);
    }
}
