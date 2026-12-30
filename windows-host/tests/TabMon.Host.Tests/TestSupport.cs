using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using TabMon.Core;

namespace TabMon.Host.Tests;

/// <summary>
/// Stands in for a hardware encoder: keyframes are SPS + PPS + a 3000-byte IDR slice (several UDP
/// fragments), other frames a 300-byte P slice. Honours ForceKeyframe like a real encoder.
/// </summary>
internal sealed class SyntheticEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame) : VideoEncoderBase(settings, onFrame)
{
    /// <summary>sps_in_constructed_no_vui from the golden vectors, and what the rewriter makes of it.</summary>
    public static readonly byte[] Sps = Convert.FromHexString("6742c028da01401964");
    public static readonly byte[] RewrittenSps = Convert.FromHexString("6742c028da0140196806d0442350");
    public static readonly byte[] Pps = [0x68, 0xCE, 0x3C, 0x80];

    private volatile bool _running;
    private int _count;

    public override string Description => "synthetic";

    public int ForcedKeyframes { get; private set; }

    public override void Start() => _running = true;

    public override void Stop() => _running = false;

    protected override void ApplyRate()
    {
    }

    public override void Encode(VideoFrame frame, ulong ptsUs)
    {
        if (!_running) return;
        var key = TakeForceKeyframe();
        if (key) ForcedKeyframes++;
        var n = _count++;
        var slice = new byte[key ? 3_000 : 300];
        slice.AsSpan().Fill(0xAB); // no start-code look-alikes
        slice[0] = key ? (byte)0x65 : (byte)0x41;
        slice[1] = (byte)(0x80 | (n & 0x7F));
        IReadOnlyList<byte[]> nals = key ? [Sps, Pps, slice] : [slice];
        Deliver(nals, key, ptsUs, MonotonicClock.NowNs);
    }
}

internal sealed class RecordingInjector : IInputInjector
{
    public ConcurrentQueue<object> Events { get; } = new();

    public InjectorMode Mode { get; private set; }

    public event Action? TextInputFocused
    {
        add { }
        remove { }
    }

    public void SetMode(InjectorMode mode) => Mode = mode;

    public void SetTarget(DisplayTarget? target)
    {
    }

    public void Reset() => Events.Enqueue("reset");

    public void Handle(InputPointerPayload pointer) => Events.Enqueue(pointer);

    public void Handle(InputScrollPayload scroll) => Events.Enqueue(scroll);

    public void Handle(InputSwipePayload swipe) => Events.Enqueue(swipe);

    public void Handle(InputSwipeTrackPayload track) => Events.Enqueue(track);

    public void Handle(InputMoveRelPayload moveRel) => Events.Enqueue(moveRel);

    public void Handle(InputTextPayload text) => Events.Enqueue(text);

    public void Handle(InputKeyPayload key) => Events.Enqueue(key);

    public void Handle(InputHardwareKeyPayload key) => Events.Enqueue(key);

    public void Handle(InputMouseRelPayload mouse) => Events.Enqueue(mouse);
}

internal sealed class TestPlatform : IHostPlatform
{
    public string Name => "test";

    public bool InputPermitted => false;

    public bool CanCaptureScreen => false;

    public bool SupportsSystemAudio => false;

    public RecordingInjector Injector { get; } = new();

    public ConcurrentQueue<SyntheticEncoder> Encoders { get; } = new();

    public bool KeepAwake { get; private set; }

    public IVideoEncoder CreateEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame)
    {
        var encoder = new SyntheticEncoder(settings, onFrame);
        Encoders.Enqueue(encoder);
        return encoder;
    }

    public IFrameSource? CreateScreenCapture(int width, int height, int fps) => null;

    public IInputInjector CreateInputInjector(int videoWidth, int videoHeight) => Injector;

    public IServiceAdvertiser? CreateAdvertiser() => null;

    public void SetDisplayKeepAwake(bool keepAwake) => KeepAwake = keepAwake;

    public IDisposable? ConfigureVideoSocket(Socket socket, IPEndPoint destination) => null;
}

/// <summary>A host on an ephemeral port with the test platform, torn down after the test.</summary>
internal sealed class TestHost : IDisposable
{
    private readonly string _directory;

    public TestHost(string pin = "123456", bool pairing = false, bool tunnel = false, Action<ulong, string>? writeClipboard = null)
    {
        _directory = Path.Combine(Path.GetTempPath(), $"tabmon-host-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_directory);
        Pin = pin;
        Store = pairing ? new PairedDeviceStore(Path.Combine(_directory, "paired-devices.json")) : null;
        Session = new HostSession(new HostConfiguration
        {
            Port = 0,
            Pin = pin,
            ServiceName = "TabMon Test",
            TestPattern = true,
            Advertise = false,
            PairedDevices = Store,
            WriteClipboard = writeClipboard,
            TunnelMode = tunnel ? new TunnelMode.Manual("wss://tunnel.invalid/") : new TunnelMode.Off(),
            TunnelPort = tunnel ? (ushort)0 : null,
        }, Platform);
        Session.Start();
    }

    public string Pin { get; }

    public TestPlatform Platform { get; } = new();

    public PairedDeviceStore? Store { get; }

    public HostSession Session { get; }

    public ushort Port => Session.Port;

    public static async Task<T> EventuallyAsync<T>(Func<T> probe, Func<T, bool> done, string what, int timeoutMs = 5_000)
    {
        var deadline = Environment.TickCount64 + timeoutMs;
        while (true)
        {
            var value = probe();
            if (done(value)) return value;
            if (Environment.TickCount64 > deadline) throw new TimeoutException($"timed out waiting for {what}");
            await Task.Delay(20);
        }
    }

    public void Dispose()
    {
        Session.Dispose();
        try
        {
            Directory.Delete(_directory, recursive: true);
        }
        catch (IOException)
        {
        }
    }
}

/// <summary>
/// The tablet side of the protocol, enough to drive the host end to end: TCP (or WebSocket) control
/// stream, optional UDP video socket, the PIN / device-key handshake, frame reassembly.
/// </summary>
internal sealed class FakeTablet : IAsyncDisposable
{
    private readonly Func<ReadOnlyMemory<byte>, Task> _send;
    private readonly Func<Memory<byte>, CancellationToken, Task<int>> _receive;
    private readonly IDisposable _connection;
    private readonly List<byte> _buffer = [];

    private FakeTablet(Func<ReadOnlyMemory<byte>, Task> send, Func<Memory<byte>, CancellationToken, Task<int>> receive, IDisposable connection, UdpClient? udp)
    {
        _send = send;
        _receive = receive;
        _connection = connection;
        Udp = udp;
    }

    public UdpClient? Udp { get; }

    public ushort UdpPort => Udp is null ? (ushort)0 : (ushort)((IPEndPoint)Udp.Client.LocalEndPoint!).Port;

    /// <summary>Frames skipped by <see cref="ExpectAsync"/> while it looked for another type.</summary>
    public List<ControlFrame> Skipped { get; } = [];

    public byte[] LastChallenge { get; private set; } = [];

    public static async Task<FakeTablet> ConnectAsync(ushort port, bool withUdp = false)
    {
        var client = new TcpClient(AddressFamily.InterNetwork) { NoDelay = true };
        await client.ConnectAsync(IPAddress.Loopback, port);
        var stream = client.GetStream();
        var udp = withUdp ? new UdpClient(new IPEndPoint(IPAddress.Loopback, 0)) : null;
        return new FakeTablet(
            bytes => stream.WriteAsync(bytes).AsTask(),
            async (buffer, ct) => await stream.ReadAsync(buffer, ct),
            client, udp);
    }

    public static async Task<FakeTablet> ConnectWebSocketAsync(ushort port)
    {
        var ws = new ClientWebSocket();
        await ws.ConnectAsync(new Uri($"ws://127.0.0.1:{port}/"), CancellationToken.None);
        return new FakeTablet(
            bytes => ws.SendAsync(bytes, WebSocketMessageType.Binary, true, CancellationToken.None).AsTask(),
            async (buffer, ct) =>
            {
                var result = await ws.ReceiveAsync(buffer, ct);
                return result.MessageType == WebSocketMessageType.Close ? 0 : result.Count;
            },
            ws, udp: null);
    }

    public Task SendAsync(ControlMessageType type, byte[]? payload = null) => _send(ControlFrame.EncodeFrame(type, payload ?? []));

    public async Task<ControlFrame> ReceiveAsync(TimeSpan? timeout = null)
    {
        using var cts = new CancellationTokenSource(timeout ?? TimeSpan.FromSeconds(5));
        var chunk = new byte[65_536];
        while (true)
        {
            if (ControlFrame.Decode(CollectionsMarshal.AsSpan(_buffer)) is { } decoded)
            {
                _buffer.RemoveRange(0, decoded.BytesConsumed);
                return decoded.Frame;
            }
            var n = await _receive(chunk, cts.Token);
            if (n == 0) throw new EndOfStreamException("host closed the connection");
            _buffer.AddRange(chunk.AsSpan(0, n));
        }
    }

    /// <summary>
    /// The next frame of this type: one skipped earlier first, else from the wire. Frames of other
    /// types are kept in <see cref="Skipped"/>. Throws <see cref="TimeoutException"/> when none comes.
    /// </summary>
    public async Task<ControlFrame> ExpectAsync(ControlMessageType type, int timeoutMs = 5_000)
    {
        var earlier = Skipped.FindIndex(f => f.Type == type);
        if (earlier >= 0)
        {
            var found = Skipped[earlier];
            Skipped.RemoveAt(earlier);
            return found;
        }
        var deadline = Environment.TickCount64 + timeoutMs;
        while (true)
        {
            var left = deadline - Environment.TickCount64;
            if (left <= 0) throw new TimeoutException($"no {type} from the host");
            ControlFrame frame;
            try
            {
                frame = await ReceiveAsync(TimeSpan.FromMilliseconds(left));
            }
            catch (OperationCanceledException)
            {
                throw new TimeoutException($"no {type} from the host");
            }
            if (frame.Type == type) return frame;
            Skipped.Add(frame);
        }
    }

    /// <summary>Whether the host closes the connection (EOF) within the timeout.</summary>
    public async Task<bool> ClosedByHostAsync(int timeoutMs = 2_000)
    {
        try
        {
            while (true) await ReceiveAsync(TimeSpan.FromMilliseconds(timeoutMs));
        }
        catch (EndOfStreamException)
        {
            return true;
        }
        catch (IOException)
        {
            return true;
        }
        catch (WebSocketException)
        {
            return true;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
    }

    /// <summary>HELLO → CHALLENGE → AUTH_PROOF; returns the host's reply (AUTH_OK or AUTH_FAIL).</summary>
    public async Task<ControlFrame> HandshakeAsync(string pin, HelloPayload hello, HelloIdentity? identity = null, byte[]? deviceKey = null)
    {
        var helloBytes = hello.Encode();
        if (identity is not null)
        {
            helloBytes = [.. helloBytes, .. identity.Encode()];
            if (hello.CapabilitiesExt != ClientCapabilitiesExt.None)
                helloBytes = [.. helloBytes, (byte)hello.CapabilitiesExt];
        }
        await SendAsync(ControlMessageType.Hello, helloBytes);
        var challenge = await ReceiveAsync();
        if (challenge.Type == ControlMessageType.AuthFail) return challenge;
        Assert.Equal(ControlMessageType.Challenge, challenge.Type);
        LastChallenge = challenge.Payload;
        var nonce = challenge.Payload[..32];
        var proof = deviceKey is not null ? DevicePairing.ComputeProof(deviceKey, nonce) : PairingCrypto.ComputeProof(pin, nonce);
        await SendAsync(ControlMessageType.AuthProof, proof);
        return await ReceiveAsync();
    }

    public async Task<(UdpVideoHeader Header, byte[] Payload)> ReceiveDatagramAsync(int timeoutMs = 5_000)
    {
        using var cts = new CancellationTokenSource(timeoutMs);
        var result = await Udp!.ReceiveAsync(cts.Token);
        var header = UdpVideoHeader.Decode(result.Buffer) ?? throw new InvalidDataException("not a TabMon video datagram");
        return (header, result.Buffer[ProtocolConstants.UdpHeaderSize..]);
    }

    /// <summary>The next frame whose fragments all arrived (loopback does not lose datagrams).</summary>
    public async Task<(UdpVideoHeader Header, byte[] Frame)> ReceiveUdpFrameAsync(int timeoutMs = 5_000)
    {
        var frames = new Dictionary<uint, SortedDictionary<ushort, byte[]>>();
        while (true)
        {
            var (header, payload) = await ReceiveDatagramAsync(timeoutMs);
            if (!frames.TryGetValue(header.FrameSeq, out var fragments)) frames[header.FrameSeq] = fragments = [];
            fragments[header.FragIdx] = payload;
            if (fragments.Count == header.FragCount) return (header, [.. fragments.Values.SelectMany(f => f)]);
        }
    }

    /// <summary>The next TCP video frame (TCP_VIDEO_FRAME), decoded.</summary>
    public async Task<(TcpVideoFrameHeader Header, byte[] Frame)> ReceiveTcpFrameAsync(int timeoutMs = 5_000)
    {
        var frame = await ExpectAsync(ControlMessageType.TcpVideoFrame, timeoutMs);
        return TcpVideoFrameHeader.Decode(frame.Payload);
    }

    public static byte[] NalTypes(byte[] accessUnit) => [.. AnnexB.NalUnits(accessUnit).Select(n => AnnexB.NalType(n))];

    public ValueTask DisposeAsync()
    {
        _connection.Dispose();
        Udp?.Dispose();
        return ValueTask.CompletedTask;
    }
}
