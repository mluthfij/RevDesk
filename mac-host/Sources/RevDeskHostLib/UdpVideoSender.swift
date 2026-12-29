import Darwin
import Foundation
import Network
import RevDeskCore

enum UdpVideoSenderError: Error, LocalizedError {
    case unsupportedAddress(String)
    case socket(String, Int32)

    var errorDescription: String? {
        switch self {
        case .unsupportedAddress(let host): return "Tablet addresses not supported for UDP: \(host)"
        case .socket(let call, let code): return "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// Sends fragmented H.264 frames over a plain BSD UDP socket so we control every socket option:
/// DSCP EF (WMM voice/video queue on the AP), a bounded send buffer, and non-blocking sends.
/// If the interface queue is full we give the frame a few milliseconds, then abandon the rest of
/// it (the caller forces a keyframe) rather than queueing stale video.
final class UdpVideoSender {
    struct Stats {
        var frames = 0
        var datagrams = 0
        var bytes = 0
        var abortedFrames = 0
    }

    private static let dscpExpeditedForwarding: Int32 = 0xB8
    private static let sendBufferBytes: Int32 = 131_072
    private static let maxWaitPerFrameNs: UInt64 = 8_000_000

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var destination = sockaddr_storage()
    private var destinationLength: socklen_t = 0
    private var stats = Stats()
    private var lastFailure: Int32 = 0

    deinit { close() }

    func open(host: NWEndpoint.Host, port: UInt16) throws {
        let (address, length, family) = try Self.socketAddress(host: host, port: port)
        let socketFd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFd >= 0 else { throw UdpVideoSenderError.socket("socket", errno) }

        var tos = Self.dscpExpeditedForwarding
        if family == AF_INET {
            setsockopt(socketFd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        } else {
            setsockopt(socketFd, IPPROTO_IPV6, IPV6_TCLASS, &tos, socklen_t(MemoryLayout<Int32>.size))
        }
        var sendBuffer = Self.sendBufferBytes
        setsockopt(socketFd, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(socketFd, F_SETFL, fcntl(socketFd, F_GETFL) | O_NONBLOCK)

        lock.lock()
        if fd >= 0 { Darwin.close(fd) }
        fd = socketFd
        destination = address
        destinationLength = length
        lastFailure = 0
        lock.unlock()
    }

    func close() {
        lock.lock()
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
        lock.unlock()
    }

    /// Returns false when the frame could not be sent completely; the decoder will need a keyframe.
    func send(frame: Data, sessionId: UInt64, frameSeq: UInt32, ptsUs: UInt64, isKeyframe: Bool) -> Bool {
        let datagrams = PacketFragmenter.fragment(
            frameData: frame, sessionId: sessionId, frameSeq: frameSeq, ptsUs: ptsUs, isKeyframe: isKeyframe)
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0, !datagrams.isEmpty else { return false }

        let deadline = DispatchTime.now().uptimeNanoseconds + Self.maxWaitPerFrameNs
        for datagram in datagrams {
            while true {
                let sent = datagram.withUnsafeBytes { raw in
                    withUnsafePointer(to: &destination) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, raw.baseAddress, raw.count, 0, $0, destinationLength)
                        }
                    }
                }
                if sent == datagram.count {
                    stats.datagrams += 1
                    stats.bytes += datagram.count
                    break
                }
                let error = errno
                let transient = error == ENOBUFS || error == EAGAIN || error == EWOULDBLOCK || error == EINTR
                guard transient, DispatchTime.now().uptimeNanoseconds < deadline else {
                    stats.abortedFrames += 1
                    if !transient {
                        lastFailure = error
                        Log.debug("sendto failed: \(String(cString: strerror(error)))")
                    }
                    return false
                }
                usleep(200)  // interface queue full: give the Wi-Fi driver a moment
            }
        }
        stats.frames += 1
        return true
    }

    /// Sends one self-contained audio datagram without blocking or retrying: if the Wi-Fi driver
    /// queue is full, dropping one 20 ms packet keeps both audio and video latency bounded.
    @discardableResult
    func sendAudio(datagram: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0, !datagram.isEmpty else { return false }
        let sent = datagram.withUnsafeBytes { raw in
            withUnsafePointer(to: &destination) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, raw.count, 0, $0, destinationLength)
                }
            }
        }
        if sent == datagram.count { return true }
        let error = errno
        let transient = error == ENOBUFS || error == EAGAIN || error == EWOULDBLOCK || error == EINTR
        if !transient {
            lastFailure = error
            Log.debug("audio sendto failed: \(String(cString: strerror(error)))")
        }
        return false
    }

    /// True when macOS refused the datagram outright. "No route to host" for a tablet that is
    /// plainly reachable over TCP means Local Network privacy is blocking this process.
    var isBlockedByLocalNetworkPrivacy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastFailure == EHOSTUNREACH || lastFailure == EPERM || lastFailure == EACCES
    }

    func takeStats() -> Stats {
        lock.lock()
        defer {
            stats = Stats()
            lock.unlock()
        }
        return stats
    }

    private static func socketAddress(host: NWEndpoint.Host, port: UInt16) throws -> (sockaddr_storage, socklen_t, Int32) {
        var storage = sockaddr_storage()
        func ipv4(_ address: IPv4Address) -> (sockaddr_storage, socklen_t, Int32) {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: address.rawValue) }
            withUnsafeMutableBytes(of: &storage) { dst in withUnsafeBytes(of: sin) { dst.copyBytes(from: $0) } }
            return (storage, socklen_t(MemoryLayout<sockaddr_in>.size), AF_INET)
        }
        switch host {
        case .ipv4(let address):
            return ipv4(address)
        case .ipv6(let address):
            if let mapped = address.asIPv4 { return ipv4(mapped) }
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            sin6.sin6_scope_id = UInt32(address.interface?.index ?? 0)
            withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: address.rawValue) }
            withUnsafeMutableBytes(of: &storage) { dst in withUnsafeBytes(of: sin6) { dst.copyBytes(from: $0) } }
            return (storage, socklen_t(MemoryLayout<sockaddr_in6>.size), AF_INET6)
        default:
            throw UdpVideoSenderError.unsupportedAddress("\(host)")
        }
    }
}
