using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// Sends fragmented H.264 frames over a plain UDP socket so every socket option is ours: DSCP EF
/// where the OS honours it (Windows needs qWAVE, see <see cref="IHostPlatform.ConfigureVideoSocket"/>),
/// a bounded send buffer, and non-blocking sends. If the interface queue is full the frame gets a
/// few milliseconds, then the rest of it is abandoned (the caller forces a keyframe) rather than
/// queueing stale video.
/// </summary>
public sealed class UdpVideoSender : IDisposable
{
    public record struct Stats(int Frames, int Datagrams, long Bytes, int AbortedFrames);

    private const int DscpExpeditedForwarding = 0xB8;
    private const int SendBufferBytes = 131_072;
    private const long MaxWaitPerFrameNs = 8_000_000;
    private const int SioUdpConnReset = -1_744_830_452; // _WSAIOW(IOC_VENDOR, 12)

    private readonly Lock _gate = new();
    private readonly Func<Socket, IPEndPoint, IDisposable?>? _configure;
    private Socket? _socket;
    private IDisposable? _socketMarking;
    private Stats _stats;
    private SocketError _lastFailure;

    /// <param name="configure">Extra marking for each new socket (qWAVE); what it returns is disposed before the socket closes.</param>
    public UdpVideoSender(Func<Socket, IPEndPoint, IDisposable?>? configure = null) => _configure = configure;

    public void Open(IPAddress address, ushort port)
    {
        if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
        var destination = new IPEndPoint(address, port);
        var socket = new Socket(address.AddressFamily, SocketType.Dgram, ProtocolType.Udp);
        IDisposable? marking = null;
        try
        {
            try
            {
                if (address.AddressFamily == AddressFamily.InterNetwork)
                {
                    socket.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.TypeOfService, DscpExpeditedForwarding);
                }
                else
                {
                    socket.SetSocketOption(SocketOptionLevel.IPv6, (SocketOptionName)(OperatingSystem.IsMacOS() ? 36 : OperatingSystem.IsWindows() ? 39 : 67), DscpExpeditedForwarding); // IPV6_TCLASS
                }
            }
            catch (SocketException)
            {
                // Windows ignores or refuses IP_TOS; qWAVE marks the flow instead.
            }
            socket.SendBufferSize = SendBufferBytes;
            if (OperatingSystem.IsWindows())
            {
                // An ICMP "port unreachable" (tablet app restarting) must not fail every later send.
                socket.IOControl(SioUdpConnReset, [0, 0, 0, 0], null);
            }
            socket.Connect(destination);
            socket.Blocking = false;
            marking = _configure?.Invoke(socket, destination);
        }
        catch
        {
            marking?.Dispose();
            socket.Dispose();
            throw;
        }
        lock (_gate)
        {
            CloseSocket();
            _socket = socket;
            _socketMarking = marking;
            _lastFailure = SocketError.Success;
        }
    }

    public void Close()
    {
        lock (_gate) CloseSocket();
    }

    public void Dispose() => Close();

    private void CloseSocket()
    {
        _socketMarking?.Dispose();
        _socketMarking = null;
        _socket?.Dispose();
        _socket = null;
    }

    /// <summary>Returns false when the frame could not be sent completely; the decoder will need a keyframe.</summary>
    public bool Send(byte[] frame, ulong sessionId, uint frameSeq, ulong ptsUs, bool isKeyframe)
    {
        var datagrams = PacketFragmenter.Fragment(frame, sessionId, frameSeq, ptsUs, isKeyframe);
        lock (_gate)
        {
            if (_socket is not { } socket || datagrams.Count == 0) return false;
            var deadline = MonotonicClock.NowNs + MaxWaitPerFrameNs;
            foreach (var datagram in datagrams)
            {
                while (true)
                {
                    var sent = SendOnce(socket, datagram, out var error);
                    if (error == SocketError.Success && sent == datagram.Length)
                    {
                        _stats.Datagrams++;
                        _stats.Bytes += datagram.Length;
                        break;
                    }
                    var transient = IsTransient(error);
                    if (!transient || MonotonicClock.NowNs >= deadline)
                    {
                        _stats.AbortedFrames++;
                        if (!transient && !IsPeerGone(error))
                        {
                            _lastFailure = error;
                            Log.Debug($"sendto gagal: {error}");
                        }
                        return false;
                    }
                    PauseBriefly(); // interface queue full: give the Wi-Fi driver a moment
                }
            }
            _stats.Frames++;
            return true;
        }
    }

    /// <summary>
    /// Sends one self-contained audio datagram without blocking or retrying: if the driver queue is
    /// full, dropping one 20 ms packet keeps both audio and video latency bounded.
    /// </summary>
    public bool SendAudio(byte[] datagram)
    {
        lock (_gate)
        {
            if (_socket is not { } socket || datagram.Length == 0) return false;
            var sent = SendOnce(socket, datagram, out var error);
            if (error == SocketError.Success && sent == datagram.Length) return true;
            if (!IsTransient(error) && !IsPeerGone(error))
            {
                _lastFailure = error;
                Log.Debug($"audio sendto gagal: {error}");
            }
            return false;
        }
    }

    /// <summary>
    /// True when the OS refused the datagram outright. On macOS "No route to host" for a tablet that is
    /// plainly reachable over TCP means Local Network privacy is blocking this process; on Windows an
    /// access-denied send points at a firewall or security suite.
    /// </summary>
    public bool IsBlockedByLocalNetworkPolicy
    {
        get
        {
            lock (_gate) return _lastFailure is SocketError.HostUnreachable or SocketError.AccessDenied or SocketError.NetworkUnreachable;
        }
    }

    public Stats TakeStats()
    {
        lock (_gate)
        {
            var stats = _stats;
            _stats = default;
            return stats;
        }
    }

    private static int SendOnce(Socket socket, byte[] datagram, out SocketError error)
    {
        try
        {
            return socket.Send(datagram, 0, datagram.Length, SocketFlags.None, out error);
        }
        catch (ObjectDisposedException)
        {
            error = SocketError.NotSocket;
            return 0;
        }
    }

    private static bool IsTransient(SocketError error) =>
        error is SocketError.NoBufferSpaceAvailable or SocketError.WouldBlock or SocketError.Interrupted or SocketError.IOPending;

    /// <summary>The tablet's port closed for a moment (app restarting): drop the frame, nothing to report.</summary>
    private static bool IsPeerGone(SocketError error) => error is SocketError.ConnectionRefused or SocketError.ConnectionReset;

    private static void PauseBriefly()
    {
        var until = Stopwatch.GetTimestamp() + Stopwatch.Frequency / 5_000; // 200 µs
        while (Stopwatch.GetTimestamp() < until) Thread.Yield();
    }
}
