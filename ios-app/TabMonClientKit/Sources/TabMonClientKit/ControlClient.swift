import Foundation
import RevDeskCore

/// Device keys for remembered Macs (`ClientCapabilities.pairing`). Called on the control thread.
public protocol PairingKeyStore: AnyObject {
    var deviceId: Data { get }
    var deviceName: String { get }
    /// Stored key for this Mac, or nil.
    func key(forHost hostId: Data) -> Data?
    /// The Mac saved this device after a correct PIN: store the derived key.
    func paired(hostId: Data, hostName: String, deviceKey: Data)
    /// The Mac no longer knows this device (removed there): drop the local key.
    func forgotten(hostId: Data)
    /// Authenticated with a pairing-aware Mac.
    func authenticated(hostId: Data, hostName: String, status: PairingStatus)
}

/// What the control channel reports. Every call arrives on the client's reader thread.
public protocol ControlClientDelegate: AnyObject {
    func controlClient(_ client: ControlClient, stateChanged state: ControlClient.State, detail: String)
    /// After every successful (re)authentication, before any video of that session.
    func controlClient(_ client: ControlClient, authenticated session: AuthOkPayload, hostAddress: String?)
    func controlClient(_ client: ControlClient, videoConfig: VideoConfigPayload)
    /// TCP transport: a frame that is decodable (P-frames after a host-side drop are held back).
    func controlClient(_ client: ControlClient, tcpVideoFrame data: Data, seq: UInt32, ptsUs: UInt64, keyframe: Bool)
    func controlClient(_ client: ControlClient, rttMs: Int)
    /// Wrong PIN, protocol mismatch or rate limit: the client has stopped for good.
    func controlClient(_ client: ControlClient, fatalError reason: AuthFailReason?, message: String)

    func controlClient(_ client: ControlClient, inputState: InputState)
    func controlClient(_ client: ControlClient, audioState: AudioState)
    func controlClient(_ client: ControlClient, tcpAudioFrame: Data)
    func controlClientShowKeyboard(_ client: ControlClient)
    func controlClient(_ client: ControlClient, inputLock: InputLockStatusPayload)
    func controlClient(_ client: ControlClient, inputFeatures: HostInputFeatures)
    func controlClient(_ client: ControlClient, micRequest enabled: Bool)
    func controlClient(_ client: ControlClient, cameraRequest: CameraRequestPayload)
    /// File and terminal traffic (`remoteStatus` … `terminalControl`).
    func controlClient(_ client: ControlClient, remoteMessage type: ControlMessageType, payload: Data)
    func controlClient(_ client: ControlClient, clipboardFromTablet: Bool)
}

public extension ControlClientDelegate {
    func controlClient(_ client: ControlClient, inputState: InputState) {}
    func controlClient(_ client: ControlClient, audioState: AudioState) {}
    func controlClient(_ client: ControlClient, tcpAudioFrame: Data) {}
    func controlClientShowKeyboard(_ client: ControlClient) {}
    func controlClient(_ client: ControlClient, inputLock: InputLockStatusPayload) {}
    func controlClient(_ client: ControlClient, inputFeatures: HostInputFeatures) {}
    func controlClient(_ client: ControlClient, micRequest enabled: Bool) {}
    func controlClient(_ client: ControlClient, cameraRequest: CameraRequestPayload) {}
    func controlClient(_ client: ControlClient, remoteMessage type: ControlMessageType, payload: Data) {}
    func controlClient(_ client: ControlClient, clipboardFromTablet: Bool) {}
}

/// TCP (or WebSocket) control channel to the Mac: HELLO → CHALLENGE → AUTH_PROOF → AUTH_OK, then a
/// PING every second, keyframe and parameter requests, input, and (TCP transport) whole video frames.
/// Port of the Android client's `ControlClient`.
///
/// Reconnects by itself with a 1 s → 2 s → 4 s backoff, except when the host rejects the PIN or the
/// protocol version. Nothing is written to the socket from the caller's thread, so every public
/// method is safe on the main thread.
public final class ControlClient: @unchecked Sendable {
    public enum State: Sendable {
        case connecting, authenticating, connected, reconnecting, stopped
    }

    /// One way to reach the Mac (LAN, VPN or WSS) with its transport settings.
    public struct Route: Equatable, Sendable {
        public var endpoint: Endpoint
        public var tcp: Bool
        public var remote: Bool

        public init(endpoint: Endpoint, tcp: Bool, remote: Bool) {
            self.endpoint = endpoint
            self.tcp = endpoint.useWebSocket || tcp
            self.remote = endpoint.useWebSocket || remote
        }

        public var label: String {
            if endpoint.useWebSocket { return "WSS \(endpoint.displayHost)" }
            return (remote ? "VPN " : "LAN ") + endpoint.displayHost
        }
    }

    public struct Options: Sendable {
        public var routes: [Route]
        /// PIN or passphrase; empty to log in with a remembered device key only.
        public var secret: String
        public var udpPort: UInt16
        public var width: UInt16
        public var height: UInt16
        public var fps: UInt8
        public var bitrateKbps: UInt16
        public var capabilities: ClientCapabilities
        /// Sent only together with the pairing identity.
        public var capabilitiesExt: ClientCapabilitiesExt

        public init(routes: [Route], secret: String, udpPort: UInt16, width: UInt16, height: UInt16, fps: UInt8,
                    bitrateKbps: UInt16, capabilities: ClientCapabilities, capabilitiesExt: ClientCapabilitiesExt = []) {
            self.routes = routes
            self.secret = secret
            self.udpPort = udpPort
            self.width = width
            self.height = height
            self.fps = fps
            self.bitrateKbps = bitrateKbps
            self.capabilities = capabilities
            self.capabilitiesExt = capabilitiesExt
        }
    }

    static let connectTimeout: TimeInterval = 5
    static let remoteConnectTimeout: TimeInterval = 10
    static let multiRouteConnectTimeout: TimeInterval = 2.5
    static let multiRouteVpnConnectTimeout: TimeInterval = 4
    static let handshakeTimeout: TimeInterval = 5
    static let remoteHandshakeTimeout: TimeInterval = 20
    static let readTick: TimeInterval = 0.25
    static let deadAfter: TimeInterval = 8
    static let remoteDeadAfter: TimeInterval = 12
    static let pingInterval: TimeInterval = 1
    static let remotePingInterval: TimeInterval = 2
    static let backoff: [TimeInterval] = [1, 2, 4]
    static let remoteBackoff: [TimeInterval] = [1, 2, 4, 8]
    static let maxIdrIntervalNs: UInt64 = 3_000_000_000
    static let maxQueuedCameraFrames = 4
    static let maxQueuedMicFrames = 10

    /// The keyframe asked for cannot arrive sooner than a round trip.
    static func idrIntervalNs(rttNs: UInt64) -> UInt64 {
        min(maxIdrIntervalNs, max(ProtocolConstants.minIdrIntervalNs, 2 * rttNs))
    }

    public weak var pairingKeys: PairingKeyStore?
    private let lock = NSLock()
    private var current: Connection?

    public init() {}

    /// Starts (or restarts) a connection over the first route that works.
    public func connect(_ options: Options, delegate: ControlClientDelegate) throws {
        let keys = pairingKeys
        let keyOnly = keys != nil && options.secret.isEmpty
        let routes = keyOnly ? options.routes : options.routes.filter {
            $0.endpoint.useWebSocket ? TunnelConfig.isValidTunnelSecret(options.secret) : PairingCrypto.isValidSecret(options.secret)
        }
        guard !routes.isEmpty else {
            throw ProtocolError.invalidValue(options.routes.first?.endpoint.useWebSocket == true
                ? "Tunnel passphrase must be 12–128 characters without control characters"
                : "PIN must be 6 digits, or a 12–128 character passphrase")
        }
        disconnect()
        var opts = options
        opts.routes = routes
        if keys != nil { opts.capabilities.insert(.pairing) } else { opts.capabilities.remove(.pairing) }
        let connection = Connection(client: self, options: opts, keys: keys, delegate: delegate)
        lock.withLock { current = connection }
        connection.start()
    }

    /// Sends DISCONNECT (if authenticated) and stops reconnecting. The delegate hears nothing more.
    public func disconnect() {
        let connection = lock.withLock { () -> Connection? in
            defer { current = nil }
            return current
        }
        connection?.stop()
    }

    private var connection: Connection? { lock.withLock { current } }

    public var isAuthenticated: Bool { connection?.authenticated ?? false }

    /// The route the current connection is using (the one that authenticated, once connected).
    public var currentRoute: Route? { connection?.route }

    /// Asks the host for a keyframe; throttled. Returns false if dropped.
    @discardableResult
    public func requestIdr(lastGoodSeq: Int64) -> Bool { connection?.requestIdr(lastGoodSeq: lastGoodSeq) ?? false }

    public func updateParams(fps: UInt8, bitrateKbps: UInt16) { connection?.updateParams(fps: fps, bitrateKbps: bitrateKbps) }

    public func sendPointer(_ p: InputPointerPayload) { send(.inputPointer, p.encode()) }
    public func sendScroll(_ p: InputScrollPayload) { send(.inputScroll, p.encode()) }
    public func sendSwipe(_ p: InputSwipePayload) { send(.inputSwipe, p.encode()) }
    /// Only once the host sent `inputFeatures` with `.swipeTracking`.
    public func sendSwipeTrack(_ p: InputSwipeTrackPayload) { send(.inputSwipeTrack, p.encode()) }
    public func sendMoveRel(_ p: InputMoveRelPayload) { send(.inputMoveRel, p.encode()) }
    public func sendText(_ text: String, submitEnter: Bool) { send(.inputText, InputTextPayload(text: text, submitEnter: submitEnter).encode()) }
    public func sendKey(_ key: SpecialKey) { send(.inputKey, InputKeyPayload(key: key).encode()) }
    /// Only once the host sent `inputFeatures` with `.hardwareKeyboard`.
    public func sendHardwareKey(_ p: InputHardwareKeyPayload) { send(.inputHardwareKey, p.encode()) }
    /// Only once the host sent `inputFeatures` with `.mouseRelative`.
    public func sendMouseRel(_ p: InputMouseRelPayload) { send(.inputMouseRel, p.encode()) }
    public func sendSetAudio(_ enabled: Bool) { send(.setAudio, SetAudioPayload(enabled: enabled).encode()) }
    public func sendSetInputLock(_ locked: Bool) { send(.setInputLock, SetInputLockPayload(locked: locked).encode()) }
    public func sendMicStatus(_ state: MicState) { send(.micStatus, MicStatusPayload(state: state).encode()) }
    public func sendCameraStatus(_ p: CameraStatusPayload) { send(.cameraStatus, p.encode()) }
    /// Tells the host to stop or resume video while the screen is not shown (files page, background).
    /// The host takes it only from sessions that declared `.remoteAccess`.
    public func sendSetVideoPaused(_ paused: Bool) {
        guard let c = connection, c.options.capabilitiesExt.contains(.remoteAccess) else { return }
        c.sendInput(.setVideoPaused, Data([paused ? 1 : 0]))
    }

    /// File / terminal messages to the host, in order, never dropped.
    public func sendRemote(_ type: ControlMessageType, _ payload: Data) {
        guard let c = connection, c.options.capabilitiesExt.contains(.remoteAccess) else { return }
        c.sendInput(type, payload)
    }

    /// Text for the Mac's clipboard. False without a session that declared `.clipboard`.
    @discardableResult
    public func sendClipboard(_ text: String) -> Bool {
        guard let c = connection, c.authenticated, c.options.capabilitiesExt.contains(.clipboard) else { return false }
        let content = DevicePairing.utf8Prefix(text, maxBytes: ClipboardDataPayload.maxContentBytes)
        c.sendInput(.clipboardData, ClipboardDataPayload(kind: ClipboardDataPayload.kindText, content: content).encode())
        return true
    }

    /// One camera access unit; false when dropped because the link is backed up.
    @discardableResult
    public func sendCameraFrame(_ p: CameraFramePayload) -> Bool { connection?.sendBounded(.cameraFrame, p.encode(), camera: true) ?? false }

    /// One mic frame; dropped when the link is backed up (a live call beats a late one).
    public func sendMicFrame(_ frame: Data) { _ = connection?.sendBounded(.micFrame, frame, camera: false) }

    private func send(_ type: ControlMessageType, _ payload: Data) { connection?.sendInput(type, payload) }

    // MARK: - Connection

    private struct FatalAuth: Error {
        let reason: AuthFailReason?
        let message: String
    }

    fileprivate final class Connection: @unchecked Sendable {
        unowned let client: ControlClient
        let options: Options
        let keys: PairingKeyStore?
        weak var delegate: ControlClientDelegate?

        private let writer = DispatchQueue(label: "tabmon.control.writer", qos: .userInteractive)
        private let stateLock = NSLock()
        private var transport: ByteTransport?
        private var thread: Thread?
        private var pinger: DispatchSourceTimer?

        private var _stopped = false
        private var _userStopped = false
        private var _authenticated = false
        private var _routeIndex = 0
        private var reqFps: UInt8
        private var reqBitrate: UInt16

        private var transportMode: TransportMode = .udp
        private var idrSent = false
        private var lastIdrNs: UInt64 = 0
        private var lastRttNs: UInt64 = 0
        private var micQueued = 0
        private var cameraQueued = 0

        // TCP video gate (reader thread only).
        private var tcpLastSeq: Int64 = -1
        private var tcpLastDelivered: Int64 = -1
        private var tcpAwaitingKeyframe = true
        private var videoAck = false

        init(client: ControlClient, options: Options, keys: PairingKeyStore?, delegate: ControlClientDelegate) {
            self.client = client
            self.options = options
            self.keys = keys
            self.delegate = delegate
            reqFps = options.fps
            reqBitrate = options.bitrateKbps
        }

        var stopped: Bool { stateLock.withLock { _stopped } }
        var authenticated: Bool { stateLock.withLock { _authenticated } }
        var route: Route { stateLock.withLock { options.routes[_routeIndex] } }

        func start() {
            let t = Thread { [self] in run() }
            t.name = "tabmon-control"
            t.qualityOfService = .userInteractive
            thread = t
            t.start()
        }

        /// The writer sends DISCONNECT, then closes the socket.
        func stop() {
            let sayGoodbye: Bool = stateLock.withLock {
                _userStopped = true
                _stopped = true
                return _authenticated
            }
            writer.async { [self] in
                if sayGoodbye { try? write(.disconnect, Data()) }
                closeTransport()
            }
        }

        private func run() {
            var failures = 0
            var roundStart = 0
            while !stopped {
                var reason = "connection ended"
                var wasAuthenticated = false
                do {
                    wasAuthenticated = try session()
                } catch let fatal as FatalAuth {
                    let notify: Bool = stateLock.withLock {
                        _stopped = true
                        return !_userStopped
                    }
                    closeTransport()
                    if notify { delegate?.controlClient(client, fatalError: fatal.reason, message: fatal.message) }
                    break
                } catch let error as TransportError {
                    reason = error.description
                } catch let error as ProtocolError {
                    reason = "pesan tidak valid dari host (\(error))"
                } catch {
                    reason = "\(error)"
                }
                let (wasAuth, userStopped) = stateLock.withLock { () -> (Bool, Bool) in
                    let a = _authenticated
                    _authenticated = false
                    return (a, _userStopped)
                }
                if wasAuth { wasAuthenticated = true }
                pinger?.cancel()
                pinger = nil
                if !userStopped || !wasAuth { closeTransport() }
                if stopped { break }
                let routes = options.routes
                if wasAuthenticated {
                    failures = 0
                    roundStart = stateLock.withLock { _routeIndex }
                } else if routes.count > 1 {
                    // Not reachable this way: try the next route now, back off after a whole round.
                    let next = (stateLock.withLock { _routeIndex } + 1) % routes.count
                    stateLock.withLock { _routeIndex = next }
                    if next != roundStart {
                        notify(.reconnecting, "\(reason) — trying \(routes[next].label)…")
                        continue
                    }
                }
                let backoff = route.remote ? ControlClient.remoteBackoff : ControlClient.backoff
                let delay = backoff[min(failures, backoff.count - 1)]
                failures += 1
                notify(.reconnecting, "\(reason) — reconnecting in \(Int(delay)) s")
                let until = Date().addingTimeInterval(delay)
                while Date() < until && !stopped { Thread.sleep(forTimeInterval: 0.1) }
            }
            let userStopped = stateLock.withLock { _userStopped }
            if !userStopped { delegate?.controlClient(client, stateChanged: .stopped, detail: "stopped") }
        }

        /// One TCP or WebSocket connection. Returns true if it got as far as AUTH_OK.
        private func session() throws -> Bool {
            let route = self.route
            let endpoint = route.endpoint
            let remote = route.remote
            notify(.connecting, endpoint.displayHost)
            let multi = options.routes.count > 1
            let connectTimeout = endpoint.useWebSocket || !multi
                ? (remote ? ControlClient.remoteConnectTimeout : ControlClient.connectTimeout)
                : (remote ? ControlClient.multiRouteVpnConnectTimeout : ControlClient.multiRouteConnectTimeout)
            let handshakeTimeout = remote ? ControlClient.remoteHandshakeTimeout : ControlClient.handshakeTimeout
            let deadAfter = remote ? ControlClient.remoteDeadAfter : ControlClient.deadAfter
            let pingInterval = remote ? ControlClient.remotePingInterval : ControlClient.pingInterval

            if stopped { throw TransportError.stopped }
            let t: ByteTransport
            if let tunnel = endpoint.tunnel {
                t = try WebSocketTransport.connect(tunnel, timeout: connectTimeout)
            } else {
                t = try TcpTransport.connect(host: endpoint.host, port: endpoint.port, timeout: connectTimeout)
            }
            stateLock.withLock { transport = t }
            if stopped {
                closeTransport()
                throw TransportError.stopped
            }
            var reader = FrameReader(transport: t)

            notify(.authenticating, endpoint.useWebSocket ? "verifying passphrase" : "verifying PIN")
            let pairingKeys = options.capabilities.contains(.pairing) ? keys : nil
            let udpPort = route.tcp ? 0 : options.udpPort
            var hello = HelloPayload(udpPort: udpPort, width: options.width, height: options.height, fps: reqFps,
                                     bitrateKbps: reqBitrate, transport: route.tcp ? .tcp : .udp,
                                     capabilities: options.capabilities).encode()
            if let pairingKeys {
                hello.append(HelloIdentity(deviceId: pairingKeys.deviceId, name: pairingKeys.deviceName).encode())
                if options.capabilitiesExt.rawValue != 0 { hello.append(options.capabilitiesExt.rawValue) }
            }
            try write(.hello, hello)

            let deadline = Date().addingTimeInterval(handshakeTimeout)
            var frame = try reader.next(before: deadline, stopped: { self.stopped })
            if frame.type == .authFail { throw authFailure(frame.payload) }
            let pairingChallengeSize = 32 + 1 + HelloIdentity.idSize
            guard frame.type == .challenge,
                  frame.payload.count == 32 || (pairingKeys != nil && frame.payload.count >= pairingChallengeSize)
            else { throw ProtocolError.invalidValue("expected CHALLENGE") }
            let payload = [UInt8](frame.payload)
            let nonce = Data(payload[0..<32])
            var challengeHostId: Data?
            var knownDevice = false
            if pairingKeys != nil, payload.count >= pairingChallengeSize {
                knownDevice = payload[32] & 1 != 0
                challengeHostId = Data(payload[33..<(33 + HelloIdentity.idSize)])
            }
            let storedKey = challengeHostId.flatMap { pairingKeys?.key(forHost: $0) }
            let proof: Data
            var usedDeviceKey = false
            if knownDevice, let storedKey {
                proof = DevicePairing.computeProof(deviceKey: storedKey, nonce: nonce)
                usedDeviceKey = true
            } else {
                if let hostId = challengeHostId, storedKey != nil { pairingKeys?.forgotten(hostId: hostId) }
                if options.secret.isEmpty {
                    throw FatalAuth(reason: .badPin, message: storedKey != nil
                        ? "This host removed this device from its saved devices. Enter the PIN to pair again."
                        : "This device is not paired with this host yet. Enter the PIN once to pair.")
                }
                proof = PairingCrypto.computeProof(pin: options.secret, nonce: nonce)
            }
            try write(.authProof, proof)

            frame = try reader.next(before: deadline, stopped: { self.stopped })
            if frame.type == .authFail {
                let failure = authFailure(frame.payload)
                if usedDeviceKey, let fatal = failure as? FatalAuth, fatal.reason == .badPin, let hostId = challengeHostId {
                    pairingKeys?.forgotten(hostId: hostId)
                    throw FatalAuth(reason: .badPin, message: "The pairing key no longer matches. Enter the PIN to pair again.")
                }
                throw failure
            }
            guard frame.type == .authOk else { throw ProtocolError.invalidValue("expected AUTH_OK") }
            let ok = try AuthOkPayload.decode(frame.payload)
            if let pairingKeys, challengeHostId != nil, let paired = Self.parsePairing(authOk: frame.payload) {
                if paired.status == .newlyPaired && !usedDeviceKey && !options.secret.isEmpty {
                    pairingKeys.paired(hostId: paired.hostId, hostName: paired.hostName,
                                       deviceKey: DevicePairing.deriveDeviceKey(secret: options.secret, nonce: nonce,
                                                                                deviceId: pairingKeys.deviceId, hostId: paired.hostId))
                }
                pairingKeys.authenticated(hostId: paired.hostId, hostName: paired.hostName, status: paired.status)
            }
            transportMode = ok.transport
            tcpLastSeq = -1
            tcpLastDelivered = -1
            tcpAwaitingKeyframe = true
            videoAck = false
            stateLock.withLock {
                idrSent = false
                _authenticated = true
            }
            if stopped { return true }
            delegate?.controlClient(client, authenticated: ok, hostAddress: t.peerAddress)
            notify(.connected, endpoint.useWebSocket ? "WSS" : (ok.transport == .udp ? "UDP" : "TCP"))

            let timer = DispatchSource.makeTimerSource(queue: writer)
            timer.schedule(deadline: .now(), repeating: pingInterval)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                try? self.write(.ping, PingPayload(timestampMs: Self.nowMs()).encode())
            }
            timer.resume()
            pinger = timer

            var lastInbound = Date()
            while !stopped {
                guard let next = try reader.next(timeout: ControlClient.readTick) else {
                    if Date().timeIntervalSince(lastInbound) > deadAfter {
                        throw TransportError.webSocket("host has not responded for \(Int(deadAfter)) seconds")
                    }
                    continue
                }
                lastInbound = Date()
                if try !handle(next) { break }
            }
            return true
        }

        /// Returns false when the host said goodbye.
        private func handle(_ frame: ControlFrame) throws -> Bool {
            let payload = frame.payload
            let delegate = stopped ? nil : self.delegate
            switch frame.type {
            case .videoConfig:
                delegate?.controlClient(client, videoConfig: try VideoConfigPayload.decode(payload))
            case .tcpVideoFrame:
                try onTcpVideo(payload, delegate: delegate)
            case .pong:
                let sent = try PingPayload.decode(payload).timestampMs
                let now = Self.nowMs()
                if now >= sent, now - sent < 60_000 {
                    stateLock.withLock { lastRttNs = (now - sent) * 1_000_000 }
                    delegate?.controlClient(client, rttMs: Int(now - sent))
                }
            case .ping:
                post(.pong, payload)
            case .inputStatus:
                delegate?.controlClient(client, inputState: try InputStatusPayload.decode(payload).state)
            case .audioStatus:
                delegate?.controlClient(client, audioState: try AudioStatusPayload.decode(payload).state)
            case .tcpAudioFrame:
                delegate?.controlClient(client, tcpAudioFrame: payload)
            case .showKeyboard:
                delegate?.controlClientShowKeyboard(client)
            case .inputLockStatus:
                delegate?.controlClient(client, inputLock: try InputLockStatusPayload.decode(payload))
            case .inputFeatures:
                let features = try InputFeaturesPayload.decode(payload).features
                videoAck = features.contains(.videoAck)
                delegate?.controlClient(client, inputFeatures: features)
            case .micRequest:
                if options.capabilities.contains(.microphone) {
                    delegate?.controlClient(client, micRequest: try MicRequestPayload.decode(payload).enabled)
                }
            case .cameraRequest:
                if options.capabilitiesExt.contains(.camera) {
                    delegate?.controlClient(client, cameraRequest: try CameraRequestPayload.decode(payload))
                }
            case .remoteStatus, .fileResponse, .fileChunk, .fileAck, .terminalData, .terminalControl:
                if options.capabilitiesExt.contains(.remoteAccess) {
                    delegate?.controlClient(client, remoteMessage: frame.type, payload: payload)
                }
            case .clipboardStatus:
                if options.capabilitiesExt.contains(.clipboard) {
                    delegate?.controlClient(client, clipboardFromTablet: try ClipboardStatusPayload.decode(payload).fromTablet)
                }
            case .disconnect:
                throw TransportError.webSocket("host stopped")
            default:
                break  // nothing else is expected after AUTH_OK
            }
            return true
        }

        private func onTcpVideo(_ payload: Data, delegate: ControlClientDelegate?) throws {
            let (header, annexB) = try TcpVideoFrameHeader.decode(payload)
            deliverTcpVideo(header, annexB, delegate: delegate)
            // Only after the decoder took the frame: the host then never queues more video than the
            // link and the decoder keep up with.
            if videoAck { post(.videoAck, VideoAckPayload(frameSeq: header.frameSeq).encode()) }
        }

        private func deliverTcpVideo(_ header: TcpVideoFrameHeader, _ annexB: Data, delegate: ControlClientDelegate?) {
            guard transportMode == .tcp, !annexB.isEmpty else { return }
            let seq = header.frameSeq
            let keyframe = header.flags.contains(.keyframe)
            if tcpLastSeq >= 0 {
                let step = FrameReassembler.seqDiff(seq, UInt32(truncatingIfNeeded: tcpLastSeq))
                if step <= 0 { return }
                if step > 1 { tcpAwaitingKeyframe = true }  // the host dropped a frame under backpressure
            }
            tcpLastSeq = Int64(seq)
            if tcpAwaitingKeyframe {
                if !keyframe {
                    requestIdr(lastGoodSeq: tcpLastDelivered)
                    return
                }
                tcpAwaitingKeyframe = false
            }
            tcpLastDelivered = Int64(seq)
            delegate?.controlClient(client, tcpVideoFrame: annexB, seq: seq, ptsUs: header.ptsUs, keyframe: keyframe)
        }

        @discardableResult
        func requestIdr(lastGoodSeq: Int64) -> Bool {
            let allowed: Bool = stateLock.withLock {
                guard _authenticated, !_stopped else { return false }
                let now = DispatchTime.now().uptimeNanoseconds
                if idrSent && now - lastIdrNs < ControlClient.idrIntervalNs(rttNs: lastRttNs) { return false }
                idrSent = true
                lastIdrNs = now
                return true
            }
            if allowed {
                post(.requestIdr, RequestIdrPayload(lastGoodSeq: UInt32(truncatingIfNeeded: max(0, lastGoodSeq))).encode())
            }
            return allowed
        }

        func updateParams(fps: UInt8, bitrateKbps: UInt16) {
            stateLock.withLock {
                reqFps = fps
                reqBitrate = bitrateKbps
            }
            if authenticated { post(.updateParams, UpdateParamsPayload(fps: fps, bitrateKbps: bitrateKbps).encode()) }
        }

        func sendInput(_ type: ControlMessageType, _ payload: Data) {
            if authenticated && !stopped { post(type, payload) }
        }

        /// Camera and mic frames: at most a few may wait for the socket; newer ones are dropped.
        func sendBounded(_ type: ControlMessageType, _ payload: Data, camera: Bool) -> Bool {
            guard authenticated, !stopped else { return false }
            if camera && !options.capabilitiesExt.contains(.camera) { return false }
            let admitted: Bool = stateLock.withLock {
                if camera {
                    guard cameraQueued < ControlClient.maxQueuedCameraFrames else { return false }
                    cameraQueued += 1
                } else {
                    guard micQueued < ControlClient.maxQueuedMicFrames else { return false }
                    micQueued += 1
                }
                return true
            }
            guard admitted else { return false }
            writer.async { [self] in
                stateLock.withLock { if camera { cameraQueued -= 1 } else { micQueued -= 1 } }
                do { try write(type, payload) } catch { closeTransport() }
            }
            return true
        }

        private func authFailure(_ payload: Data) -> Error {
            let reason = payload.first.flatMap(AuthFailReason.init(rawValue:))
            switch reason {
            case .busy: return TransportError.webSocket("Another device is using this host")
            case .badPin: return FatalAuth(reason: reason, message: "Incorrect PIN. Check the latest PIN in RevDesk on the host (it changes each time the host starts).")
            case .badVersion: return FatalAuth(reason: reason, message: "Protocol mismatch. Update this app and RevDesk on the host.")
            case .rateLimited: return FatalAuth(reason: reason, message: "Too many incorrect PIN attempts. Wait 30 seconds.")
            case nil: return FatalAuth(reason: nil, message: "Host rejected the connection")
            }
        }

        /// Queues a frame on the writer; never blocks the caller.
        private func post(_ type: ControlMessageType, _ payload: Data) {
            writer.async { [self] in
                do { try write(type, payload) } catch { closeTransport() }  // the reader notices and reconnects
            }
        }

        private func write(_ type: ControlMessageType, _ payload: Data) throws {
            guard let t = stateLock.withLock({ transport }) else { throw TransportError.closed }
            try t.write(ControlFrame(type: type, payload: payload).encode())
        }

        private func closeTransport() {
            let t: ByteTransport? = stateLock.withLock {
                defer { transport = nil }
                return transport
            }
            t?.close()
        }

        private func notify(_ state: State, _ detail: String) {
            if !stopped { delegate?.controlClient(client, stateChanged: state, detail: detail) }
        }

        /// The pairing tail of AUTH_OK: status · hostId(16) · nameLen · name.
        static func parsePairing(authOk payload: Data) -> AuthOkPairing? {
            let bytes = [UInt8](payload)
            let base = AuthOkPayload.size
            guard bytes.count >= base + 1 + HelloIdentity.idSize + 1,
                  let status = PairingStatus(rawValue: bytes[base]) else { return nil }
            let hostId = Data(bytes[(base + 1)..<(base + 1 + HelloIdentity.idSize)])
            let nameLen = Int(bytes[base + 1 + HelloIdentity.idSize])
            let nameStart = base + 2 + HelloIdentity.idSize
            let name = bytes.count >= nameStart + nameLen
                ? String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self) : "Mac"
            return AuthOkPairing(status: status, hostId: hostId, hostName: DevicePairing.sanitizeName(name, fallback: "Mac"))
        }

        static func nowMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    }
}

/// Splits the control byte stream into frames.
struct FrameReader {
    let transport: ByteTransport
    private var buffer = Data()

    init(transport: ByteTransport) { self.transport = transport }

    /// The next whole frame, waiting at most `timeout`; nil on timeout.
    mutating func next(timeout: TimeInterval) throws -> ControlFrame? {
        if let frame = try take() { return frame }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            guard let chunk = try transport.read(timeout: remaining) else { return nil }
            buffer.append(chunk)
            if let frame = try take() { return frame }
        }
    }

    /// The next frame before `deadline` (handshake), polling `stopped` every tick.
    mutating func next(before deadline: Date, stopped: () -> Bool) throws -> ControlFrame {
        while true {
            if stopped() { throw TransportError.stopped }
            if let frame = try next(timeout: min(ControlClient.readTick, max(0.01, deadline.timeIntervalSinceNow))) {
                return frame
            }
            if Date() > deadline { throw TransportError.timedOut }
        }
    }

    private mutating func take() throws -> ControlFrame? {
        guard let (frame, consumed) = try ControlFrame.decode(from: buffer) else { return nil }
        buffer = consumed == buffer.count ? Data() : buffer.subdata(in: consumed..<buffer.count)
        return frame
    }
}
