import Darwin
import Foundation
import RevDeskCore

/// Receives the Mac's video (and audio) datagrams on one UDP port, bound once and kept across
/// reconnects so every HELLO announces the same port, and rebuilds frames with a `FrameReassembler`.
/// Port of the Android client's `UdpVideoReceiver`.
public final class UdpVideoReceiver: @unchecked Sendable {
    public struct Frame: Sendable {
        public var data: Data
        public var seq: UInt32
        public var ptsUs: UInt64
        public var keyframe: Bool
    }

    public static let receiveBufferBytes: Int32 = 1 << 20
    static let tickMs: Int32 = 25
    static let idrRetryNs: UInt64 = 300_000_000

    /// A whole frame, on the receiver thread.
    public var onFrame: ((Frame) -> Void)?
    /// Frames were lost (or none has arrived yet): ask the host for a keyframe.
    public var onKeyframeNeeded: ((Int64) -> Void)?
    /// One self-contained audio frame (`ImaAdpcmCodec.decodeFrame`), on the receiver thread.
    public var onAudioFrame: ((Data) -> Void)?

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var thread: Thread?
    private var running = false
    /// Bumped by every start: a loop from before a stop / start pair ends instead of running twice.
    private var generation = 0
    /// Held by the running loop, so a new one starts only after the old one left.
    private let loopGroup = DispatchGroup()
    private var sessionId: UInt64 = 0
    private var expectedHost: String?

    private let reassembler = FrameReassembler()
    private var _framesReceived = 0
    private var _bytesReceived = 0
    private var _gapCount = 0
    private var _foreignCount = 0

    public init() {}

    deinit { close() }

    public var framesReceived: Int { lock.withLock { _framesReceived } }
    public var bytesReceived: Int { lock.withLock { _bytesReceived } }
    public var gapCount: Int { lock.withLock { _gapCount } }
    public var foreignCount: Int { lock.withLock { _foreignCount } }

    /// Opens the socket once (dual-stack); later calls return the same port.
    public func bind() throws -> UInt16 {
        try lock.withLock {
            if fd >= 0 { return Self.localPort(fd) }
            let s = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
            guard s >= 0 else { throw TransportError.io(errno) }
            var zero: Int32 = 0
            setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
            var size = Self.receiveBufferBytes
            setsockopt(s, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = 0
            addr.sin6_addr = in6addr_any
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard rc == 0 else {
                let code = errno
                Darwin.close(s)
                throw TransportError.io(code)
            }
            fd = s
            return Self.localPort(s)
        }
    }

    /// Starts receiving for a session; datagrams from other sessions or addresses are dropped.
    public func start(sessionId: UInt64, host: String?) throws {
        _ = try bind()
        lock.withLock {
            self.sessionId = sessionId
            expectedHost = host.map(TcpTransport.unmapIPv4)
        }
        let myGeneration: Int? = lock.withLock {
            if running { return nil }
            running = true
            generation += 1
            return generation
        }
        guard let myGeneration else { return }
        _ = loopGroup.wait(timeout: .now() + 0.2)
        loopGroup.enter()
        let t = Thread { [self] in
            loop(generation: myGeneration)
            loopGroup.leave()
        }
        t.name = "tabmon-video-rx"
        t.qualityOfService = .userInteractive
        lock.withLock { thread = t }
        t.start()
    }

    /// Stops the thread; the socket (and its port) stays open for the next session.
    public func stop() {
        lock.withLock { running = false }
    }

    public func close() {
        lock.withLock {
            running = false
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }
    }

    private func loop(generation myGeneration: Int) {
        let s = lock.withLock { fd }
        guard s >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 1_500)
        var activeSession: UInt64 = 0
        var lastIdrRequestNs = DispatchTime.now().uptimeNanoseconds
        let r = reassembler
        while true {
            let (isRunning, session, expected) = lock.withLock { (running && generation == myGeneration, sessionId, expectedHost) }
            guard isRunning else { break }
            if session != activeSession {
                activeSession = session
                r.reset()
                lastIdrRequestNs = DispatchTime.now().uptimeNanoseconds  // give the first keyframe 300 ms
            }
            var result = FrameReassembler.Result.none
            var pfd = pollfd(fd: s, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Self.tickMs)
            var now = DispatchTime.now().uptimeNanoseconds
            if ready > 0 {
                var from = sockaddr_storage()
                var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = buffer.withUnsafeMutableBytes { raw in
                    withUnsafeMutablePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(s, raw.baseAddress, raw.count, 0, $0, &fromLen)
                        }
                    }
                }
                now = DispatchTime.now().uptimeNanoseconds
                if n < 0 {
                    if errno == EBADF { break }
                } else if n > 0 {
                    let source = TcpTransport.numericHost(from, len: fromLen)
                    if expected == nil || source == expected {
                        result = handle(buffer: buffer, count: n, session: session, now: now)
                    } else {
                        lock.withLock { _foreignCount += 1 }
                    }
                }
            } else if ready < 0 && errno != EINTR {
                break
            }

            if result == .frameReady {
                lock.withLock { _framesReceived += 1 }
                onFrame?(Frame(data: r.readyFrameData(), seq: r.readySeq, ptsUs: r.readyPtsUs, keyframe: r.readyKeyframe))
            }
            r.checkTimeout(nowNs: now)
            if r.needsIdr || (r.isAwaitingKeyframe && now - lastIdrRequestNs >= Self.idrRetryNs) {
                r.clearNeedsIdr()
                lastIdrRequestNs = now
                onKeyframeNeeded?(r.lastCompletedSeq)
            }
            let gaps = r.gapCount
            lock.withLock { _gapCount = gaps }
        }
    }

    private func handle(buffer: [UInt8], count: Int, session: UInt64, now: UInt64) -> FrameReassembler.Result {
        if count >= 2, buffer[0] == AudioConstants.udpMagic[0], buffer[1] == AudioConstants.udpMagic[1] {
            if let frame = ImaAdpcmCodec.unwrapUdp(Data(buffer[0..<count]), expectedSessionId: session) {
                onAudioFrame?(frame)
            } else {
                lock.withLock { _foreignCount += 1 }
            }
            return .none
        }
        lock.withLock { _bytesReceived += count }
        return buffer.withUnsafeBytes { raw in
            reassembler.feed(UnsafeRawBufferPointer(rebasing: raw[0..<count]), expectedSessionId: session, nowNs: now)
        }
    }

    private static func localPort(_ fd: Int32) -> UInt16 {
        var addr = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return UInt16(bigEndian: addr.sin6_port)
    }
}
