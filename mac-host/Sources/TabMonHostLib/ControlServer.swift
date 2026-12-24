import Foundation
import Network
import TabMonCore

/// What a tablet asked for in HELLO, plus where it connected from.
struct ClientRequest {
    let hello: HelloPayload
    let host: NWEndpoint.Host
    let ip: String
}

/// What the host grants (sent back in AUTH_OK).
struct NegotiatedStream: Equatable {
    var width: Int
    var height: Int
    var fps: Int
    var bitrateKbps: Int
    var transport: TransportMode
    var inputState: InputState = .unavailable
    var audioState: AudioState = .unavailable
}

/// All delegate calls arrive on the control server's queue.
protocol ControlServerDelegate: AnyObject {
    func controlServer(_ server: ControlServer, negotiate request: ClientRequest) -> NegotiatedStream
    func controlServer(_ server: ControlServer, didAuthenticate request: ClientRequest, sessionId: UInt64, stream: NegotiatedStream)
    func controlServer(_ server: ControlServer, didRequestKeyframeFor sessionId: UInt64)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didRequestFps fps: Int, bitrateKbps: Int)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceivePointer pointer: InputPointerPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveScroll scroll: InputScrollPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveSwipe swipe: InputSwipePayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMoveRel moveRel: InputMoveRelPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveText text: InputTextPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveKey key: InputKeyPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didSetAudioEnabled enabled: Bool)
    func controlServer(_ server: ControlServer, sessionDidEnd sessionId: UInt64, reason: String)
}

/// TCP control channel: Bonjour advertising, PIN challenge-response, one active tablet,
/// heartbeats, IDR / parameter requests, touch input, and (fallback mode) whole video frames.
final class ControlServer {
    static let staleAfterNs: UInt64 = 4_000_000_000
    static let handshakeTimeoutNs: UInt64 = 10_000_000_000
    /// TCP fallback: once this much video is queued and unacknowledged by the stack, new frames are
    /// dropped (and a keyframe forced) instead of building a latency backlog.
    static let maxTcpInflightBytes = 96 * 1_024
    /// Audio gets a small extra margin over video so a keyframe does not immediately mute it.
    static let maxTcpAudioInflightBytes = maxTcpInflightBytes + 16 * 1_024

    let port: UInt16
    let serviceName: String
    let txtRecord: [String: String]
    weak var delegate: ControlServerDelegate?
    /// Called if the listener cannot start (port busy, …).
    var onFatalError: ((String) -> Void)?

    let queue = DispatchQueue(label: "tabmon.control", qos: .userInteractive)
    private let pin: String
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ClientConnection] = [:]
    private var active: ClientConnection?
    private let rateLimiter = AuthRateLimiter()
    private let idrThrottle = IdrThrottle()
    private var heartbeat: DispatchSourceTimer?

    // Snapshot of the active connection for the encoder thread (TCP fallback sends).
    private let activeLock = NSLock()
    private var activeSnapshot: ClientConnection?

    private static let fromClient: Set<ControlMessageType> = [
        .hello, .authProof, .requestIdr, .updateParams, .ping, .pong, .disconnect,
        .inputPointer, .inputScroll, .inputSwipe, .inputMoveRel, .inputText, .inputKey,
        .setAudio,
    ]

    init(port: UInt16, pin: String, serviceName: String, txtRecord: [String: String]) {
        self.port = port
        self.pin = pin
        self.serviceName = serviceName
        self.txtRecord = txtRecord
    }

    func start() throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        parameters.serviceClass = .interactiveVideo
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw ProtocolError.invalidValue("port") }
        let listener = try NWListener(using: parameters, on: nwPort)
        listener.service = NWListener.Service(
            name: serviceName, type: ProtocolConstants.serviceType, domain: nil, txtRecord: NWTXTRecord(txtRecord).data)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Log.info("Control server siap di port \(self?.port ?? 0) (Bonjour \(ProtocolConstants.serviceType))")
            case .failed(let error):
                self?.onFatalError?("Control server gagal: \(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        self.listener = listener

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkTimeouts() }
        timer.resume()
        heartbeat = timer
    }

    func stop() {
        queue.sync {
            if let active { send(.disconnect, to: active) }
            for client in Array(connections.values) { close(client, reason: "host berhenti", notify: false) }
            heartbeat?.cancel()
            heartbeat = nil
            listener?.cancel()
            listener = nil
        }
    }

    /// Sends SPS/PPS (raw NAL, no start code) to the active tablet.
    func sendVideoConfig(sps: Data, pps: Data) {
        queue.async { [self] in
            guard let active else { return }
            send(ControlFrame(type: .videoConfig, payload: VideoConfigPayload(sps: sps, pps: pps).encode()), to: active)
        }
    }

    /// Tells the tablet whether its touches now reach macOS. Only tablets that asked for touch
    /// input get it: older ones would not know the message.
    func sendInputStatus(_ state: InputState, sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilities.contains(.touchInput) else { return }
            send(ControlFrame(type: .inputStatus, payload: InputStatusPayload(state: state).encode()), to: active)
        }
    }

    /// Prompts the tablet to open its virtual keyboard compose bar (if enabled on the tablet).
    func sendShowKeyboard(sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilities.contains(.touchInput) else { return }
            send(.showKeyboard, to: active)
        }
    }

    /// Tells the tablet the host's current audio capture state (only tablets declaring CAP_AUDIO).
    func sendAudioStatus(_ state: AudioState, sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilities.contains(.audio) else { return }
            send(ControlFrame(type: .audioStatus, payload: AudioStatusPayload(state: state).encode()), to: active)
        }
    }

    /// TCP fallback audio. Drops the 20 ms frame cleanly when inflight exceeds the bounded limit.
    @discardableResult
    func sendTcpAudioFrame(sessionId: UInt64, frame: Data) -> Bool {
        activeLock.lock()
        let client = activeSnapshot
        activeLock.unlock()
        guard let client, client.sessionId == sessionId, client.capabilities.contains(.audio) else { return false }
        let bytes = ControlFrame(type: .tcpAudioFrame, payload: frame).encode()
        guard client.reserve(bytes.count, limit: Self.maxTcpAudioInflightBytes) else { return false }
        client.connection.send(content: bytes, completion: .contentProcessed { _ in client.release(bytes.count) })
        return true
    }

    /// TCP fallback video. Called from the encoder's output thread. Returns false when the frame
    /// was dropped because older frames are still queued (the caller then forces a keyframe).
    func sendTcpVideoFrame(sessionId: UInt64, frameSeq: UInt32, ptsUs: UInt64, isKeyframe: Bool, data: Data) -> Bool {
        activeLock.lock()
        let client = activeSnapshot
        activeLock.unlock()
        guard let client, client.sessionId == sessionId else { return false }

        var payload = TcpVideoFrameHeader(
            frameSeq: frameSeq, flags: isKeyframe ? [.keyframe, .endOfFrame] : [.endOfFrame], ptsUs: ptsUs
        ).encode()
        payload.append(data)
        let bytes = ControlFrame(type: .tcpVideoFrame, payload: payload).encode()
        guard client.reserve(bytes.count, limit: Self.maxTcpInflightBytes) else { return false }
        client.connection.send(content: bytes, completion: .contentProcessed { _ in client.release(bytes.count) })
        return true
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        guard case .hostPort(let host, _) = connection.endpoint else {
            connection.cancel()
            return
        }
        let client = ClientConnection(connection: connection, host: host, ip: Self.describe(host))
        connections[ObjectIdentifier(client)] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .failed(let error): self.close(client, reason: "koneksi gagal: \(error.localizedDescription)")
            case .cancelled: self.close(client, reason: "koneksi ditutup")
            default: break
            }
        }
        connection.start(queue: queue)
        Log.info("Tablet terhubung dari \(client.ip), menunggu autentikasi…")
        receive(client)
    }

    private func receive(_ client: ClientConnection) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !client.closed else { return }
            if let data, !data.isEmpty {
                client.buffer.append(data)
                client.lastInboundNs = Self.now()
                self.process(client)
            }
            if client.closed { return }
            if isComplete || error != nil {
                self.close(client, reason: error.map { "error jaringan: \($0.localizedDescription)" } ?? "tablet menutup koneksi")
                return
            }
            self.receive(client)
        }
    }

    private func process(_ client: ClientConnection) {
        do {
            while !client.closed {
                // Reject host->client message types before buffering anything for them.
                if client.buffer.count >= 4,
                   let type = ControlMessageType(rawValue: client.buffer[client.buffer.startIndex + 3]),
                   !Self.fromClient.contains(type) {
                    throw ProtocolError.invalidValue("type \(type) tidak boleh dari tablet")
                }
                guard let (frame, consumed) = try ControlFrame.decode(from: client.buffer) else { return }
                client.buffer.removeFirst(consumed)
                try handle(frame, from: client)
            }
        } catch ProtocolError.unsupportedVersion(let version) {
            Log.warn("Tablet \(client.ip) memakai protokol v\(version); host memakai v\(ProtocolConstants.version).")
            fail(client, .badVersion)
        } catch {
            Log.warn("Pesan tidak valid dari \(client.ip): \(error)")
            close(client, reason: "pesan tidak valid")
        }
    }

    private func handle(_ frame: ControlFrame, from client: ClientConnection) throws {
        switch (client.state, frame.type) {
        case (.awaitingHello, .hello):
            let hello = try HelloPayload.decode(frame.payload)
            if rateLimiter.isBlocked(ip: client.ip, nowMs: Self.nowMs()) {
                Log.warn("Tablet \(client.ip) diblokir sementara (terlalu banyak PIN salah).")
                return fail(client, .rateLimited)
            }
            // Another live tablet keeps the slot. The same address reconnecting (Wi-Fi blip, app
            // restart) may take over at once; it still has to prove the PIN.
            if let active, active !== client, active.ip != client.ip,
               Self.now() &- active.lastInboundNs < Self.staleAfterNs {
                Log.warn("Menolak \(client.ip): sudah ada tablet aktif (\(active.ip)).")
                return fail(client, .busy)
            }
            let nonce = PairingCrypto.generateNonce32()
            client.state = .awaitingProof(nonce: nonce, request: ClientRequest(hello: hello, host: client.host, ip: client.ip))
            send(ControlFrame(type: .challenge, payload: nonce), to: client)

        case (.awaitingProof(let nonce, let request), .authProof):
            guard PairingCrypto.verifyProof(pin: pin, nonce: nonce, proof: frame.payload) else {
                rateLimiter.recordFailure(ip: client.ip, nowMs: Self.nowMs())
                Log.warn("PIN salah dari \(client.ip).")
                return fail(client, .badPin)
            }
            rateLimiter.recordSuccess(ip: client.ip)
            if let previous = active, previous !== client {
                close(previous, reason: "digantikan koneksi baru")
            }
            guard let delegate else { return close(client, reason: "host belum siap") }
            let stream = delegate.controlServer(self, negotiate: request)
            let sessionId = PairingCrypto.generateSessionId()
            client.state = .authenticated(sessionId: sessionId)
            client.sessionId = sessionId
            client.capabilities = request.hello.capabilities
            setActive(client)
            idrThrottle.reset()
            let ok = AuthOkPayload(
                sessionId: sessionId, width: UInt16(stream.width), height: UInt16(stream.height),
                fps: UInt8(stream.fps), transport: stream.transport, inputState: stream.inputState,
                audioState: stream.audioState)
            send(ControlFrame(type: .authOk, payload: ok.encode()), to: client)
            Log.info("Tablet \(client.ip) terautentikasi: \(stream.width)x\(stream.height) @ \(stream.fps) fps, \(stream.bitrateKbps) kbps, \(stream.transport == .udp ? "UDP" : "TCP")")
            delegate.controlServer(self, didAuthenticate: request, sessionId: sessionId, stream: stream)

        case (.authenticated(let sessionId), .requestIdr):
            _ = try RequestIdrPayload.decode(frame.payload)
            if idrThrottle.shouldAllow(nowNs: Self.now()) {
                delegate?.controlServer(self, didRequestKeyframeFor: sessionId)
            }

        case (.authenticated(let sessionId), .updateParams):
            let params = try UpdateParamsPayload.decode(frame.payload).validated()
            delegate?.controlServer(self, sessionId: sessionId, didRequestFps: Int(params.fps), bitrateKbps: Int(params.bitrateKbps))

        case (.authenticated(let sessionId), .inputPointer):
            let pointer = try InputPointerPayload.decode(frame.payload)
            if client.capabilities.contains(.touchInput) {
                delegate?.controlServer(self, sessionId: sessionId, didReceivePointer: pointer)
            }

        case (.authenticated(let sessionId), .inputScroll):
            let scroll = try InputScrollPayload.decode(frame.payload)
            if client.capabilities.contains(.touchInput) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveScroll: scroll)
            }

        case (.authenticated(let sessionId), .inputSwipe):
            let swipe = try InputSwipePayload.decode(frame.payload)
            if client.capabilities.contains(.touchInput) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveSwipe: swipe)
            }

        case (.authenticated(let sessionId), .inputMoveRel):
            let moveRel = try InputMoveRelPayload.decode(frame.payload)
            if client.capabilities.contains(.touchInput) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveMoveRel: moveRel)
            }

        case (.authenticated(let sessionId), .inputText):
            let text = try InputTextPayload.decode(frame.payload)
            if client.capabilities.contains(.touchInput) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveText: text)
            }

        case (.authenticated(let sessionId), .inputKey):
            let key = try InputKeyPayload.decode(frame.payload)
            if client.capabilities.contains(.touchInput) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveKey: key)
            }

        case (.authenticated(let sessionId), .setAudio):
            let toggle = try SetAudioPayload.decode(frame.payload)
            if client.capabilities.contains(.audio) {
                delegate?.controlServer(self, sessionId: sessionId, didSetAudioEnabled: toggle.enabled)
            }

        case (.authenticated, .ping):
            send(ControlFrame(type: .pong, payload: frame.payload), to: client)

        case (.authenticated, .pong):
            break

        case (_, .disconnect):
            close(client, reason: "tablet memutuskan koneksi")

        default:
            throw ProtocolError.invalidValue("\(frame.type) tidak sah pada tahap ini")
        }
    }

    private func send(_ frame: ControlFrame, to client: ClientConnection) {
        client.connection.send(content: frame.encode(), completion: .contentProcessed { _ in })
    }

    private func send(_ type: ControlMessageType, to client: ClientConnection) {
        send(ControlFrame(type: type), to: client)
    }

    private func fail(_ client: ClientConnection, _ reason: AuthFailReason) {
        let connection = client.connection
        connection.send(
            content: ControlFrame(type: .authFail, payload: Data([reason.rawValue])).encode(),
            completion: .contentProcessed { [weak self] _ in
                self?.queue.asyncAfter(deadline: .now() + 0.2) { self?.close(client, reason: "autentikasi ditolak") }
            })
        client.state = .rejected
    }

    private func close(_ client: ClientConnection, reason: String, notify: Bool = true) {
        guard !client.closed else { return }
        client.closed = true
        client.connection.stateUpdateHandler = nil
        client.connection.cancel()
        connections[ObjectIdentifier(client)] = nil
        if active === client {
            setActive(nil)
            Log.info("Sesi tablet \(client.ip) berakhir: \(reason)")
            if notify, let sessionId = client.sessionId {
                delegate?.controlServer(self, sessionDidEnd: sessionId, reason: reason)
            }
        }
    }

    private func setActive(_ client: ClientConnection?) {
        active = client
        activeLock.lock()
        activeSnapshot = client
        activeLock.unlock()
    }

    private func checkTimeouts() {
        let now = Self.now()
        for client in Array(connections.values) {
            if client === active {
                if now &- client.lastInboundNs > Self.staleAfterNs { close(client, reason: "timeout (tidak ada heartbeat 4 detik)") }
            } else if now &- client.createdNs > Self.handshakeTimeoutNs {
                close(client, reason: "handshake timeout")
            }
        }
    }

    // MARK: - Helpers

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func nowMs() -> UInt64 { now() / 1_000_000 }

    static func describe(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return address.asIPv4.map { "\($0)" } ?? "\(address)"
        case .name(let name, _): return name
        @unknown default: return "\(host)"
        }
    }
}

private final class ClientConnection {
    enum State {
        case awaitingHello
        case awaitingProof(nonce: Data, request: ClientRequest)
        case authenticated(sessionId: UInt64)
        case rejected
    }

    let connection: NWConnection
    let host: NWEndpoint.Host
    let ip: String
    let createdNs = ControlServer.now()
    var state: State = .awaitingHello
    var sessionId: UInt64?
    var capabilities: ClientCapabilities = []
    var buffer = Data()
    var lastInboundNs = ControlServer.now()
    var closed = false

    private let inflightLock = NSLock()
    private var inflightBytes = 0

    init(connection: NWConnection, host: NWEndpoint.Host, ip: String) {
        self.connection = connection
        self.host = host
        self.ip = ip
    }

    /// An empty pipe always accepts one frame (even a large keyframe); otherwise stay under `limit`.
    func reserve(_ bytes: Int, limit: Int) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        guard inflightBytes == 0 || inflightBytes + bytes <= limit else { return false }
        inflightBytes += bytes
        return true
    }

    func release(_ bytes: Int) {
        inflightLock.lock()
        inflightBytes = max(0, inflightBytes - bytes)
        inflightLock.unlock()
    }
}
