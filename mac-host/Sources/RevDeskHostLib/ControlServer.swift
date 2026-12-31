import Foundation
import Network
import RevDeskCore

/// What a tablet asked for in HELLO, plus where it connected from.
struct ClientRequest {
    let hello: HelloPayload
    let host: NWEndpoint.Host
    let ip: String
    let viaTunnel: Bool
    /// Present only for tablets that support remembered pairing (CAP_PAIRING).
    var identity: HelloIdentity?
    /// Set once authenticated: "USB", "LAN", "VPN" or "WSS".
    var connectionKind: String = ""

    init(hello: HelloPayload, host: NWEndpoint.Host, ip: String, viaTunnel: Bool = false, identity: HelloIdentity? = nil) {
        self.hello = hello
        self.host = host
        self.ip = ip
        self.viaTunnel = viaTunnel
        self.identity = identity
    }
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
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveSwipeTrack track: InputSwipeTrackPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMoveRel moveRel: InputMoveRelPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveText text: InputTextPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveKey key: InputKeyPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveHardwareKey key: InputHardwareKeyPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMouseRel mouse: InputMouseRelPayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didSetAudioEnabled enabled: Bool)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didSetInputLock locked: Bool)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMicFrame frame: Data)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMicStatus state: MicState)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveCameraFrame frame: CameraFramePayload)
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveCameraStatus status: CameraStatusPayload)
    /// File, terminal and video-pause messages from a tablet that declared `.remoteAccess`.
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveRemote frame: ControlFrame)
    /// What a tablet that declared `.clipboard` copied (a `clipboardData` payload).
    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveClipboard payload: Data)
    func controlServer(_ server: ControlServer, sessionDidEnd sessionId: UInt64, reason: String)
    /// The tablet acknowledged TCP video, so a frame held back by `videoPipeHasRoom()` may go now.
    func controlServer(_ server: ControlServer, videoPipeDrainedFor sessionId: UInt64)
}

/// TCP control channel: Bonjour advertising, PIN challenge-response, one active tablet,
/// heartbeats, IDR / parameter requests, touch input, and (fallback mode) whole video frames.
final class ControlServer {
    private let policy: RemotePolicy
    private let loopbackPolicy = RemotePolicy.forLoopbackTcp()
    private let tunnelPolicy = RemotePolicy.forMode(remote: true)

    let port: UInt16
    let tunnelPort: UInt16?
    let serviceName: String
    let txtRecord: [String: String]
    weak var delegate: ControlServerDelegate?
    /// Called if the listener cannot start (port busy, …).
    var onFatalError: ((String) -> Void)?

    let queue = DispatchQueue(label: "revdesk.control", qos: .userInteractive)
    private let pin: String
    /// Remembered tablets; nil disables pairing (PIN-only, like older hosts).
    let pairing: PairedDeviceStore?
    private var listener: NWListener?
    private var wsListener: NWListener?
    private var connections: [ObjectIdentifier: ClientConnection] = [:]
    private var active: ClientConnection?
    private let rateLimiter: AuthRateLimiter
    private let tunnelRateLimiter: AuthRateLimiter
    private let idrThrottle = IdrThrottle()
    private var heartbeat: DispatchSourceTimer?

    // Snapshot of the active connection for the encoder thread (TCP fallback sends).
    private let activeLock = NSLock()
    private var activeSnapshot: ClientConnection?

    private static let fromClient: Set<ControlMessageType> = [
        .hello, .authProof, .requestIdr, .updateParams, .ping, .pong, .disconnect,
        .inputPointer, .inputScroll, .inputSwipe, .inputMoveRel, .inputText, .inputKey, .inputHardwareKey, .inputMouseRel,
        .setAudio, .setInputLock, .inputSwipeTrack, .micFrame, .micStatus, .videoAck,
        .cameraFrame, .cameraStatus,
        .fileRequest, .fileChunk, .fileAck, .terminalData, .terminalControl, .setVideoPaused,
        .clipboardData,
    ]

    init(port: UInt16, pin: String, serviceName: String, txtRecord: [String: String],
         remoteMode: Bool = false, tunnelPort: UInt16? = nil, pairing: PairedDeviceStore? = nil) {
        self.pairing = pairing
        if tunnelPort != nil {
            precondition(TunnelConfig.isValidTunnelSecret(pin), "Tunnel mode requires a 12-128 char passphrase")
        }
        self.port = port
        self.tunnelPort = tunnelPort
        self.pin = pin
        self.serviceName = serviceName
        self.txtRecord = txtRecord
        self.policy = RemotePolicy.forMode(remote: remoteMode)
        self.rateLimiter = AuthRateLimiter(maxFailures: policy.authMaxFailures, cooldownMs: policy.authCooldownMs)
        self.tunnelRateLimiter = AuthRateLimiter(
            maxFailures: tunnelPolicy.authMaxFailures, cooldownMs: tunnelPolicy.authCooldownMs)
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
                Log.info("Control server listening on port \(self?.port ?? 0) (Bonjour \(ProtocolConstants.serviceType))")
            case .failed(let error):
                self?.onFatalError?("Control server failed: \(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, isWebSocket: false) }
        listener.start(queue: queue)
        self.listener = listener

        if let tunnelPort {
            try startWebSocketListener(on: tunnelPort)
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkTimeouts() }
        timer.resume()
        heartbeat = timer
    }

    private func startWebSocketListener(on wsPort: UInt16) throws {
        guard let nwWsPort = NWEndpoint.Port(rawValue: wsPort) else { throw ProtocolError.invalidValue("tunnelPort") }
        let wsTcp = NWProtocolTCP.Options()
        wsTcp.noDelay = true
        let wsParams = NWParameters(tls: nil, tcp: wsTcp)
        wsParams.allowLocalEndpointReuse = true
        wsParams.serviceClass = .interactiveVideo
        wsParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwWsPort)

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = TunnelConfig.maxWebSocketMessageBytes
        wsParams.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let listener = try NWListener(using: wsParams)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Log.info("WebSocket tunnel listener ready at 127.0.0.1: \(wsPort) (loopback only, no Bonjour)")
            case .failed(let error):
                self?.onFatalError?("WebSocket listener failed: \(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, isWebSocket: true) }
        listener.start(queue: queue)
        wsListener = listener
    }

    func stop() {
        queue.sync {
            if let active { send(.disconnect, to: active) }
            for client in Array(connections.values) { close(client, reason: "host stopped", notify: false) }
            heartbeat?.cancel()
            heartbeat = nil
            wsListener?.cancel()
            wsListener = nil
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

    /// Asks the tablet to start or stop sending its microphone (only tablets declaring
    /// `.microphone`: older ones reject unknown message types).
    func sendMicRequest(_ enabled: Bool, sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilities.contains(.microphone) else { return }
            send(ControlFrame(type: .micRequest, payload: MicRequestPayload(enabled: enabled).encode()), to: active)
        }
    }

    /// Asks the tablet to start or stop its camera (only tablets declaring `.camera`: older ones
    /// reject unknown message types).
    func sendCameraRequest(_ request: CameraRequestPayload, sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilitiesExt.contains(.camera) else { return }
            send(ControlFrame(type: .cameraRequest, payload: request.encode()), to: active)
        }
    }

    /// File / terminal traffic to a tablet that declared `.remoteAccess` (older ones reject the types).
    func sendRemote(_ frame: ControlFrame, sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilitiesExt.contains(.remoteAccess) else { return }
            send(frame, to: active)
        }
    }

    /// Clipboard status to a tablet that declared `.clipboard` (older ones reject the type).
    func sendClipboard(_ frame: ControlFrame, sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilitiesExt.contains(.clipboard) else { return }
            send(frame, to: active)
        }
    }

    /// Advertises all live routes (USB/LAN/VPN/WSS) to a tablet that declared `.hostRoutes`.
    func sendHostRoutes(_ routes: [HostRoute], sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilitiesExt.contains(.hostRoutes) else { return }
            send(ControlFrame(type: .hostRoutes, payload: HostRoutesPayload(routes: routes).encode()), to: active)
        }
    }

    /// Tells the tablet whether the Mac's own keyboard and trackpad are locked (only tablets
    /// declaring CAP_INPUT_LOCK: older ones reject unknown message types).
    func sendInputLockStatus(_ state: InputLockState, reason: InputLockReason, sessionId: UInt64) {
        queue.async { [self] in
            guard let active, active.sessionId == sessionId, active.capabilities.contains(.inputLock) else { return }
            let payload = InputLockStatusPayload(state: state, reason: reason).encode()
            send(ControlFrame(type: .inputLockStatus, payload: payload), to: active)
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
        let activePolicy = effectivePolicy(for: client)
        guard client.reserve(bytes.count, limit: activePolicy.maxTcpAudioInflightBytes) else { return false }
        sendBytes(bytes, to: client) { _ in client.release(bytes.count) }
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
        let activePolicy = effectivePolicy(for: client)
        guard client.reserveVideo(bytes.count, frameSeq: frameSeq, limit: activePolicy.maxTcpInflightBytes, nowNs: Self.now())
        else { return false }
        sendBytes(bytes, to: client) { _ in client.release(bytes.count) }
        return true
    }

    /// Whether the encoder should make a new frame now. False only while a tablet that acknowledges
    /// TCP video still has about a round trip's worth on its way; the host then encodes the newest
    /// screen once an acknowledgement arrives instead of queueing frames the link cannot carry.
    func videoPipeHasRoom() -> Bool {
        activeLock.lock()
        let client = activeSnapshot
        activeLock.unlock()
        return client?.videoHasRoom(nowNs: Self.now()) ?? true
    }

    private func effectivePolicy(for client: ClientConnection) -> RemotePolicy {
        if client.isWebSocket { return tunnelPolicy }
        if AddressClassifier.isLoopbackHost(client.ip) { return loopbackPolicy }
        return policy
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection, isWebSocket: Bool) {
        guard case .hostPort(let host, _) = connection.endpoint else {
            connection.cancel()
            return
        }
        let initialIp = isWebSocket ? "tunnel" : Self.describe(host)
        let client = ClientConnection(connection: connection, host: host, ip: initialIp, isWebSocket: isWebSocket)
        connections[ObjectIdentifier(client)] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .failed(let error): self.close(client, reason: "connection failed: \(error.localizedDescription)")
            case .cancelled: self.close(client, reason: "connection closed")
            default: break
            }
        }
        connection.start(queue: queue)
        Log.info("Tablet is connected from \(client.ip) \(isWebSocket ? " (WSS tunnel)" : ""), awaiting authentication…")
        receive(client)
    }

    private func receive(_ client: ClientConnection) {
        if client.isWebSocket {
            client.connection.receiveMessage { [weak self] data, context, isComplete, error in
                guard let self, !client.closed else { return }
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if let metadata {
                    switch metadata.opcode {
                    case .binary:
                        if let data, !data.isEmpty {
                            guard client.buffer.count + data.count <= TunnelConfig.maxWebSocketMessageBytes else {
                                Log.warn("Closing WS connection \(client.ip) : buffer over 2 MB limit.")
                                self.close(client, reason: "message too large")
                                return
                            }
                            client.buffer.append(data)
                            client.lastInboundNs = Self.now()
                            self.process(client)
                        }
                    case .ping, .pong:
                        // autoReplyPing answers pings automatically; keep payloads out of the TM decoder.
                        break
                    case .close:
                        self.close(client, reason: "tablet closed the connection")
                        return
                    case .text:
                        Log.warn("Closing WS connection \(client.ip) : unsupported text frame.")
                        self.close(client, reason: "unsupported text frame")
                        return
                    default:
                        Log.warn("Closing WS \(client.ip) connection: opcode \(metadata.opcode) not supported.")
                        self.close(client, reason: "unsupported WebSocket opcode")
                        return
                    }
                }
                if client.closed { return }
                // For NWProtocolWebSocket, `isComplete` marks one logical WS message (not EOF).
                // Connection closure arrives as opcode == .close, non-nil `error`, or a final empty context.
                if let error {
                    self.close(client, reason: "network error: \(error.localizedDescription)")
                    return
                }
                if isComplete && metadata == nil && (data == nil || data?.isEmpty == true) && context?.isFinal == true {
                    self.close(client, reason: "tablet closed the connection")
                    return
                }
                self.receive(client)
            }
            return
        }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !client.closed else { return }
            if let data, !data.isEmpty {
                client.buffer.append(data)
                client.lastInboundNs = Self.now()
                self.process(client)
            }
            if client.closed { return }
            if isComplete || error != nil {
                self.close(client, reason: error.map { "network error: \($0.localizedDescription)" } ?? "tablet closed the connection")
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
                    throw ProtocolError.invalidValue("type \(type) must not be from tablet")
                }
                guard let (frame, consumed) = try ControlFrame.decode(from: client.buffer) else { return }
                client.buffer.removeFirst(consumed)
                try handle(frame, from: client)
            }
        } catch ProtocolError.unsupportedVersion(let version) {
            Log.warn("Tablet \(client.ip) uses protocol v \(version) ; host uses v \(ProtocolConstants.version).")
            fail(client, .badVersion)
        } catch {
            Log.warn("Invalid message from \(client.ip) : \(error)")
            close(client, reason: "invalid message")
        }
    }

    private func handle(_ frame: ControlFrame, from client: ClientConnection) throws {
        let activeLimiter = client.isWebSocket ? tunnelRateLimiter : rateLimiter
        let activePolicy = client.isWebSocket ? tunnelPolicy : policy
        switch (client.state, frame.type) {
        case (.awaitingHello, .hello):
            let hello = try HelloPayload.decode(frame.payload)
            if activeLimiter.isBlocked(ip: client.ip, nowMs: Self.nowMs()) {
                Log.warn("The \(client.ip) tablet is temporarily blocked (too many wrong keys).")
                return fail(client, .rateLimited)
            }
            let identity = (pairing != nil && hello.capabilities.contains(.pairing))
                ? HelloIdentity.decode(helloPayload: frame.payload) : nil
            let sameKnownDevice: Bool = {
                guard let identity, let pairing, let active, let activeId = active.deviceIdHex,
                      activeId == DevicePairing.hex(identity.deviceId),
                      pairing.key(for: identity.deviceId) != nil
                else { return false }
                return true
            }()
            // Another live tablet keeps the slot. The same address or the same known paired device
            // switching routes (LAN ↔ WSS ↔ USB) may proceed to authentication; the existing session
            // stays live until the new proof succeeds.
            if let active, active !== client, active.ip != client.ip, !sameKnownDevice,
               Self.now() &- active.lastInboundNs < activePolicy.staleAfterNs {
                Log.warn("Rejecting \(client.ip) : active tablet already exists (\(active.ip)).")
                return fail(client, .busy)
            }
            let nonce = PairingCrypto.generateNonce32()
            client.state = .awaitingProof(
                nonce: nonce,
                request: ClientRequest(hello: hello, host: client.host, ip: client.ip, viaTunnel: client.isWebSocket,
                                       identity: identity))
            if let identity, let pairing {
                let challenge = PairingChallenge(
                    nonce: nonce, knownDevice: pairing.key(for: identity.deviceId) != nil, hostId: pairing.hostId)
                send(ControlFrame(type: .challenge, payload: challenge.encode()), to: client)
            } else {
                send(ControlFrame(type: .challenge, payload: nonce), to: client)
            }

        case (.awaitingProof(let nonce, var request), .authProof):
            var pairingStatus: PairingStatus?
            if let identity = request.identity, let pairing {
                if let key = pairing.key(for: identity.deviceId),
                   DevicePairing.verifyProof(deviceKey: key, nonce: nonce, proof: frame.payload) {
                    pairingStatus = .paired
                } else if PairingCrypto.verifyProof(pin: pin, nonce: nonce, proof: frame.payload) {
                    if pairing.autoApprove {
                        let key = DevicePairing.deriveDeviceKey(
                            secret: pin, nonce: nonce, deviceId: identity.deviceId, hostId: pairing.hostId)
                        pairing.remember(deviceId: identity.deviceId, name: identity.name, key: key)
                        Log.info("New device saved: \(identity.name).")
                        pairingStatus = .newlyPaired
                    } else {
                        pairingStatus = .notSaved
                    }
                }
                if pairingStatus == nil {
                    activeLimiter.recordFailure(ip: client.ip, nowMs: Self.nowMs())
                    Log.warn("Invalid pairing key from \(client.ip) (\(identity.name)).")
                    return fail(client, .badPin)
                }
            } else {
                guard PairingCrypto.verifyProof(pin: pin, nonce: nonce, proof: frame.payload) else {
                    activeLimiter.recordFailure(ip: client.ip, nowMs: Self.nowMs())
                    Log.warn("Invalid pairing key from \(client.ip).")
                    return fail(client, .badPin)
                }
            }
            request.connectionKind = Self.connectionKind(ip: client.ip, viaTunnel: client.isWebSocket)
            activeLimiter.recordSuccess(ip: client.ip)
            if let previous = active, previous !== client {
                close(previous, reason: "replaced by a new connection")
            }
            guard let delegate else { return close(client, reason: "host not ready") }
            let stream = delegate.controlServer(self, negotiate: request)
            let sessionId = PairingCrypto.generateSessionId()
            client.state = .authenticated(sessionId: sessionId)
            client.sessionId = sessionId
            client.capabilities = request.hello.capabilities
            client.capabilitiesExt = request.hello.capabilitiesExt
            client.deviceIdHex = request.identity.map { DevicePairing.hex($0.deviceId) }
            setActive(client)
            idrThrottle.reset()
            let ok = AuthOkPayload(
                sessionId: sessionId, width: UInt16(stream.width), height: UInt16(stream.height),
                fps: UInt8(stream.fps), transport: stream.transport, inputState: stream.inputState,
                audioState: stream.audioState)
            var okPayload = ok.encode()
            if let pairingStatus, let pairing {
                okPayload.append(AuthOkPairing(status: pairingStatus, hostId: pairing.hostId, hostName: serviceName).encode())
            }
            send(ControlFrame(type: .authOk, payload: okPayload), to: client)
            var features: HostInputFeatures = []
            if !client.capabilities.isDisjoint(with: [.swipeTracking, .hardwareKeyboard, .mouseRelative]) {
                // Only now may the tablet stream swipes or physical keys: it holds them back from
                // hosts that never say so.
                features.formUnion([.swipeTracking, .hardwareKeyboard, .mouseRelative])
            }
            // Every tablet that declares one of these also reads `inputFeatures` (the microphone
            // came after it); older ones keep unknown bits and never acknowledge video.
            if !client.capabilities.isDisjoint(with: [.swipeTracking, .hardwareKeyboard, .mouseRelative, .microphone]) {
                features.insert(.videoAck)
            }
            if !features.isEmpty {
                send(ControlFrame(type: .inputFeatures, payload: InputFeaturesPayload(features: features).encode()), to: client)
            }
            if let identity = request.identity, pairingStatus != .notSaved {
                pairing?.markSeen(deviceId: identity.deviceId,
                                  connection: "\(request.connectionKind) · \(stream.transport == .udp ? "UDP" : "TCP")")
            }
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

        case (.authenticated(let sessionId), .inputSwipeTrack):
            let track = try InputSwipeTrackPayload.decode(frame.payload)
            if client.capabilities.contains(.touchInput) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveSwipeTrack: track)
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

        case (.authenticated(let sessionId), .inputHardwareKey):
            let key = try InputHardwareKeyPayload.decode(frame.payload)
            if client.capabilities.isSuperset(of: [.touchInput, .hardwareKeyboard]) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveHardwareKey: key)
            }

        case (.authenticated(let sessionId), .inputMouseRel):
            let mouse = try InputMouseRelPayload.decode(frame.payload)
            if client.capabilities.isSuperset(of: [.touchInput, .mouseRelative]) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveMouseRel: mouse)
            }

        case (.authenticated(let sessionId), .setAudio):
            let toggle = try SetAudioPayload.decode(frame.payload)
            if client.capabilities.contains(.audio) {
                delegate?.controlServer(self, sessionId: sessionId, didSetAudioEnabled: toggle.enabled)
            }

        case (.authenticated(let sessionId), .setInputLock):
            let toggle = try SetInputLockPayload.decode(frame.payload)
            if client.capabilities.contains(.inputLock) {
                delegate?.controlServer(self, sessionId: sessionId, didSetInputLock: toggle.locked)
            }

        case (.authenticated(let sessionId), .micFrame):
            if client.capabilities.contains(.microphone) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveMicFrame: frame.payload)
            }

        case (.authenticated(let sessionId), .micStatus):
            let status = try MicStatusPayload.decode(frame.payload)
            if client.capabilities.contains(.microphone) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveMicStatus: status.state)
            }

        case (.authenticated(let sessionId), .cameraFrame):
            if client.capabilitiesExt.contains(.camera) {
                delegate?.controlServer(self, sessionId: sessionId,
                                        didReceiveCameraFrame: try CameraFramePayload.decode(frame.payload))
            }

        case (.authenticated(let sessionId), .cameraStatus):
            let status = try CameraStatusPayload.decode(frame.payload)
            if client.capabilitiesExt.contains(.camera) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveCameraStatus: status)
            }

        case (.authenticated(let sessionId), .fileRequest), (.authenticated(let sessionId), .fileChunk),
             (.authenticated(let sessionId), .fileAck), (.authenticated(let sessionId), .terminalData),
             (.authenticated(let sessionId), .terminalControl), (.authenticated(let sessionId), .setVideoPaused):
            if client.capabilitiesExt.contains(.remoteAccess) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveRemote: frame)
            }

        case (.authenticated(let sessionId), .clipboardData):
            if client.capabilitiesExt.contains(.clipboard) {
                delegate?.controlServer(self, sessionId: sessionId, didReceiveClipboard: frame.payload)
            }

        case (.authenticated(let sessionId), .videoAck):
            let ack = try VideoAckPayload.decode(frame.payload)
            if client.ackVideo(upTo: ack.frameSeq, nowNs: Self.now()) {
                delegate?.controlServer(self, videoPipeDrainedFor: sessionId)
            }

        case (.authenticated, .ping):
            send(ControlFrame(type: .pong, payload: frame.payload), to: client)

        case (.authenticated, .pong):
            break

        case (_, .disconnect):
            close(client, reason: "tablet disconnected")

        default:
            throw ProtocolError.invalidValue("Invalid \(frame.type) at this stage")
        }
    }

    private func sendBytes(_ bytes: Data, to client: ClientConnection, completion: @escaping @Sendable (NWError?) -> Void) {
        let context: NWConnection.ContentContext
        if client.isWebSocket {
            let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
            context = NWConnection.ContentContext(identifier: "tm", metadata: [meta])
        } else {
            context = .defaultMessage
        }
        client.connection.send(content: bytes, contentContext: context, isComplete: true, completion: .contentProcessed(completion))
    }

    private func send(_ frame: ControlFrame, to client: ClientConnection) {
        sendBytes(frame.encode(), to: client) { _ in }
    }

    private func send(_ type: ControlMessageType, to client: ClientConnection) {
        send(ControlFrame(type: type), to: client)
    }

    private func fail(_ client: ClientConnection, _ reason: AuthFailReason) {
        sendBytes(ControlFrame(type: .authFail, payload: Data([reason.rawValue])).encode(), to: client) { [weak self] _ in
            self?.queue.asyncAfter(deadline: .now() + 0.2) { self?.close(client, reason: "authentication denied") }
        }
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
            Log.info("Tablet session from \(client.ip) ended: \(reason)")
            if notify, let sessionId = client.sessionId {
                delegate?.controlServer(self, sessionDidEnd: sessionId, reason: reason)
            }
        }
    }

    /// Drops the live session of a device that was just removed from the remembered list.
    func revoke(deviceIdHex: String) {
        queue.async { [self] in
            guard let active, let id = active.deviceIdHex, id == deviceIdHex else { return }
            close(active, reason: "device deleted from list")
        }
    }

    /// How the tablet reached this host, for the device list.
    static func connectionKind(ip: String, viaTunnel: Bool) -> String {
        if viaTunnel { return "WSS" }
        switch AddressClassifier.classify(interface: nil, address: ip) {
        case .loopback: return "USB"
        case .vpn: return "VPN"
        case .lan:
            // ZeroTier/WireGuard often use 10.x: same /24 as a local VPN interface means VPN.
            let prefix = ip.split(separator: ".").prefix(3).joined(separator: ".")
            if NetworkInfo.vpnAddresses().contains(where: { $0.address.split(separator: ".").prefix(3).joined(separator: ".") == prefix }) {
                return "VPN"
            }
            return "LAN"
        default: return "Internet"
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
            let activePolicy = client.isWebSocket ? tunnelPolicy : policy
            let seconds = activePolicy.staleAfterNs / 1_000_000_000
            if client === active {
                if now &- client.lastInboundNs > activePolicy.staleAfterNs {
                    close(client, reason: "timeout (no heartbeat for \(seconds) seconds)")
                }
            } else if now &- client.createdNs > activePolicy.handshakeTimeoutNs {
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
    let isWebSocket: Bool
    let ip: String
    let createdNs = ControlServer.now()
    var state: State = .awaitingHello
    var sessionId: UInt64?
    var capabilities: ClientCapabilities = []
    var capabilitiesExt: ClientCapabilitiesExt = []
    var deviceIdHex: String?
    var buffer = Data()
    var lastInboundNs = ControlServer.now()
    var closed = false

    private let inflightLock = NSLock()
    private var inflightBytes = 0
    /// Set by the first `videoAck`: from then on TCP video is paced by `pacer` (inflightLock).
    private var acksVideo = false
    private var pacer = VideoPacer()

    init(connection: NWConnection, host: NWEndpoint.Host, ip: String, isWebSocket: Bool) {
        self.connection = connection
        self.host = host
        self.ip = ip
        self.isWebSocket = isWebSocket
    }

    /// An empty pipe always accepts one frame (even a large keyframe); otherwise stay under `limit`.
    func reserve(_ bytes: Int, limit: Int) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        guard inflightBytes == 0 || inflightBytes + bytes <= limit else { return false }
        inflightBytes += bytes
        return true
    }

    /// TCP video. Until the tablet acknowledges frames this is `reserve`; after, the frame counts
    /// against what the tablet has not received yet (still released from `inflightBytes` once the
    /// socket took it, so audio keeps its own cap).
    func reserveVideo(_ bytes: Int, frameSeq: UInt32, limit: Int, nowNs: UInt64) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        if acksVideo {
            guard pacer.accepts(bytes: bytes) else { return false }
            pacer.noteSent(seq: frameSeq, bytes: bytes, nowNs: nowNs)
        } else {
            guard inflightBytes == 0 || inflightBytes + bytes <= limit else { return false }
        }
        inflightBytes += bytes
        return true
    }

    func videoHasRoom(nowNs: UInt64) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        return !acksVideo || pacer.hasRoom(nowNs: nowNs)
    }

    /// Returns whether the acknowledgement freed a frame.
    func ackVideo(upTo frameSeq: UInt32, nowNs: UInt64) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        acksVideo = true
        return pacer.ack(upTo: frameSeq, nowNs: nowNs)
    }

    func release(_ bytes: Int) {
        inflightLock.lock()
        inflightBytes = max(0, inflightBytes - bytes)
        inflightLock.unlock()
    }
}
