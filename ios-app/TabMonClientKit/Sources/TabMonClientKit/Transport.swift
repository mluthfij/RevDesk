import Darwin
import Foundation
import RevDeskCore

/// Where the control channel goes: a plain TCP host/port, or a `wss://` URL (Cloudflare Tunnel).
public struct Endpoint: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    /// Set for WebSocket endpoints.
    public var tunnel: TunnelEndpoint?

    public init(host: String, port: UInt16) {
        self.host = AddressClassifier.normalizeHost(host)
        self.port = port
        tunnel = nil
    }

    public init(tunnel: TunnelEndpoint) {
        host = tunnel.host
        port = tunnel.port
        self.tunnel = tunnel
    }

    public var useWebSocket: Bool { tunnel != nil }

    /// `wss://…` becomes a tunnel endpoint, anything else a host with `defaultPort`
    /// (a `host:port` suffix is honoured for IPv4 and names).
    public static func parse(_ raw: String, defaultPort: UInt16 = ProtocolConstants.defaultPort) -> Endpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") {
            return TunnelConfig.parseTunnelUrl(trimmed).map(Endpoint.init(tunnel:))
        }
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 { return Endpoint(host: host, port: port) }
            return host.isEmpty ? nil : Endpoint(host: host, port: defaultPort)
        }
        let colons = trimmed.filter { $0 == ":" }.count
        if colons == 1, let colon = trimmed.firstIndex(of: ":") {
            let host = String(trimmed[..<colon])
            guard !host.isEmpty, let port = UInt16(trimmed[trimmed.index(after: colon)...]), port > 0 else { return nil }
            return Endpoint(host: host, port: port)
        }
        return Endpoint(host: trimmed, port: defaultPort)
    }

    public var displayHost: String { tunnel?.urlString ?? (host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)") }
    public var isLoopback: Bool { !useWebSocket && AddressClassifier.isLoopbackHost(host) }
}

public enum TransportError: Error, CustomStringConvertible, Equatable {
    case resolveFailed(String)
    case connectFailed(Int32)
    case timedOut
    case closed
    case io(Int32)
    case webSocket(String)
    case stopped

    public var description: String {
        switch self {
        case .resolveFailed: return "Unknown host address"
        case .connectFailed(let code):
            switch code {
            case ECONNREFUSED: return "Host refused the connection (is RevDesk running?)"
            case EHOSTUNREACH, ENETUNREACH: return "Host is unreachable on this network"
            default: return "Connection failed (\(String(cString: strerror(code))))"
            }
        case .timedOut: return "The host did not respond"
        case .closed: return "The host closed the connection"
        case .io(let code): return "Connection lost (\(String(cString: strerror(code))))"
        case .webSocket(let message): return "WebSocket: \(message)"
        case .stopped: return "stopped"
        }
    }
}

/// A byte stream the control channel runs on. `read` and `write` may be called from different
/// threads; `close` from any thread.
public protocol ByteTransport: AnyObject {
    /// Bytes that arrived, waiting at most `timeout`. nil on timeout; throws at the end of the stream.
    func read(timeout: TimeInterval) throws -> Data?
    func write(_ data: Data) throws
    func close()
    /// The Mac's numeric address (TCP only): UDP video is accepted from it alone.
    var peerAddress: String? { get }
}

// MARK: - TCP

public final class TcpTransport: ByteTransport {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false
    public let peerAddress: String?

    private init(fd: Int32) {
        self.fd = fd
        peerAddress = Self.numericPeer(fd)
    }

    deinit { close() }

    /// Connects to the first address of `host` that answers within `timeout`.
    public static func connect(host: String, port: UInt16, timeout: TimeInterval) throws -> TcpTransport {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let first = result else { throw TransportError.resolveFailed(host) }
        defer { freeaddrinfo(first) }

        var lastError = TransportError.timedOut
        let deadline = Date().addingTimeInterval(timeout)
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            cursor = info.pointee.ai_next
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var tos: Int32 = 0xB8  // DSCP EF, a hint only
            if info.pointee.ai_family == AF_INET {
                setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
            }
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            var rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if rc != 0 && errno == EINPROGRESS {
                let remaining = max(0, deadline.timeIntervalSinceNow)
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                rc = poll(&pfd, 1, Int32(remaining * 1_000))
                if rc == 1 {
                    var soError: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
                    if soError == 0 {
                        rc = 0
                    } else {
                        lastError = .connectFailed(soError)
                        rc = -1
                    }
                } else {
                    lastError = rc == 0 ? .timedOut : .connectFailed(errno)
                    rc = -1
                }
            } else if rc != 0 {
                lastError = .connectFailed(errno)
            }
            if rc == 0 {
                _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
                return TcpTransport(fd: fd)
            }
            Darwin.close(fd)
            if deadline.timeIntervalSinceNow <= 0 { break }
        }
        throw lastError
    }

    public func read(timeout: TimeInterval) throws -> Data? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rc = poll(&pfd, 1, Int32(max(0, timeout) * 1_000))
        if rc == 0 { return nil }
        if rc < 0 {
            if errno == EINTR { return nil }
            throw TransportError.io(errno)
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        let n = recv(fd, &buffer, buffer.count, 0)
        if n == 0 { throw TransportError.closed }
        if n < 0 {
            if errno == EAGAIN || errno == EINTR { return nil }
            throw TransportError.io(errno)
        }
        return Data(buffer[0..<n])
    }

    public func write(_ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = send(fd, base + offset, raw.count - offset, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw TransportError.io(errno)
                }
                offset += n
            }
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    static func numericPeer(_ fd: Int32) -> String? {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &len) == 0 }
        }
        guard ok else { return nil }
        return numericHost(storage, len: len)
    }

    static func numericHost(_ storage: sockaddr_storage, len: socklen_t) -> String? {
        var storage = storage
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard rc == 0 else { return nil }
        return Self.unmapIPv4(String(cString: host))
    }

    /// `::ffff:a.b.c.d` → `a.b.c.d`, so IPv4 hosts compare equal on dual-stack sockets.
    public static func unmapIPv4(_ address: String) -> String {
        let lower = address.lowercased()
        if lower.hasPrefix("::ffff:"), AddressClassifier.parseIPv4(String(address.dropFirst(7))) != nil {
            return String(address.dropFirst(7))
        }
        return address
    }
}

// MARK: - WebSocket (wss:// through Cloudflare Tunnel)

/// Binary WebSocket messages carry the control stream's bytes, as in the Android client: the
/// message boundaries mean nothing, the bytes are read as one stream.
public final class WebSocketTransport: NSObject, ByteTransport, URLSessionWebSocketDelegate {
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    private let condition = NSCondition()
    private var buffer = Data()
    private var failure: TransportError?
    private var opened = false
    public var peerAddress: String? { nil }

    private override init() { super.init() }

    public static func connect(_ endpoint: TunnelEndpoint, timeout: TimeInterval) throws -> WebSocketTransport {
        guard let url = URL(string: endpoint.urlString) else { throw TransportError.resolveFailed(endpoint.urlString) }
        let transport = WebSocketTransport()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        transport.session = URLSession(configuration: config, delegate: transport, delegateQueue: queue)
        transport.task = transport.session.webSocketTask(with: url)
        transport.task.maximumMessageSize = TunnelConfig.maxWebSocketMessageBytes * 2
        transport.task.resume()

        transport.condition.lock()
        let deadline = Date().addingTimeInterval(timeout)
        while !transport.opened && transport.failure == nil {
            if !transport.condition.wait(until: deadline) { break }
        }
        let opened = transport.opened, failure = transport.failure
        transport.condition.unlock()
        guard opened else {
            transport.close()
            throw failure ?? .timedOut
        }
        transport.receiveNext()
        return transport
    }

    private func receiveNext() {
        task.receive { [weak self] result in
            guard let self else { return }
            self.condition.lock()
            switch result {
            case .success(.data(let data)):
                self.buffer.append(data)
            case .success(.string(let text)):
                self.buffer.append(Data(text.utf8))
            case .success:
                break
            case .failure(let error):
                if self.failure == nil { self.failure = .webSocket(error.localizedDescription) }
            }
            let keepGoing = self.failure == nil
            self.condition.broadcast()
            self.condition.unlock()
            if keepGoing { self.receiveNext() }
        }
    }

    public func read(timeout: TimeInterval) throws -> Data? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while buffer.isEmpty && failure == nil {
            if !condition.wait(until: deadline) { break }
        }
        if !buffer.isEmpty {
            let out = buffer
            buffer = Data()
            return out
        }
        if let failure { throw failure }
        return nil
    }

    public func write(_ data: Data) throws {
        let done = DispatchSemaphore(value: 0)
        var sendError: Error?
        task.send(.data(data)) { error in
            sendError = error
            done.signal()
        }
        if done.wait(timeout: .now() + 20) == .timedOut { throw TransportError.timedOut }
        if let sendError { throw TransportError.webSocket(sendError.localizedDescription) }
    }

    public func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        condition.lock()
        if failure == nil { failure = .closed }
        condition.broadcast()
        condition.unlock()
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        condition.lock()
        opened = true
        condition.broadcast()
        condition.unlock()
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        condition.lock()
        if failure == nil { failure = .closed }
        condition.broadcast()
        condition.unlock()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.lock()
        if failure == nil { failure = error.map { .webSocket($0.localizedDescription) } ?? .closed }
        condition.broadcast()
        condition.unlock()
    }
}
