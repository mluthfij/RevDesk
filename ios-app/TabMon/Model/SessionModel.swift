import AVFoundation
import GameController
import Observation
@preconcurrency import RevDeskCore
import TabMonClientKit
import UIKit

/// Everything needed to (re)connect, except the secret.
struct ConnectRequest: Equatable {
    var routes: [ControlClient.Route]
    /// The saved paired host this request belongs to, if any.
    var savedId: String?
    var displayName: String
    var remotePreset: Bool = false

    func withTcp() -> ConnectRequest {
        var copy = self
        copy.routes = routes.map { ControlClient.Route(endpoint: $0.endpoint, tcp: true, remote: $0.remote) }
        return copy
    }
}

/// The app's state: finding hosts, saved hosts/aliases, connecting, and one streaming session.
@MainActor
@Observable
final class SessionModel {
    enum Phase: Equatable {
        case idle
        /// Connecting or reconnecting; the text says what is happening.
        case connecting(String)
        case streaming
    }

    struct Stats: Equatable {
        var fps = 0.0
        var mbps = 0.0
        var rttMs = 0
        var transport = ""
        var dropped = 0
        var gaps = 0
    }

    // MARK: Observed state

    var settings = AppSettings.load() {
        didSet { settings.save() }
    }
    var autoConnect = false
    var discovered: [DiscoveredMac] = []
    var discoveryError: String?
    var saved: [SavedMac] = []
    var manualHosts: [SavedManualHost] = []
    var hostAliases: [String: String] = [:]

    var phase: Phase = .idle
    var message: String?
    var infoMessage: String?
    var firstFrameShown = false
    var hudVisible = false
    var keyboardBarVisible = false
    var videoSize = CGSize(width: 1_280, height: 800)
    var inputState: InputState = .unavailable
    var audioState: AudioState = .unavailable
    var lockState: InputLockState = .unavailable
    var hostFeatures: HostInputFeatures = []
    var clipboardToMac = false
    var micActive = false
    var cameraActive = false
    var currentFps: UInt8 = 60
    var currentBitrateKbps: UInt16 = 2_500
    var zoomScale: CGFloat = 1.0
    var stats = Stats()
    var toast: String?
    /// Asked for a PIN before connecting to this request (a host that does not know this device yet).
    var pinPrompt: ConnectRequest?
    /// Bumped whenever sticky modifier state changes so SwiftUI redraws the Mac key row.
    var macKeyRowRevision = 0
    let remote = RemoteAccessModel()

    // MARK: Callbacks to VideoViewController
    @ObservationIgnored var onZoomStep: ((CGFloat) -> Void)?
    @ObservationIgnored var onZoomReset: (() -> Void)?

    // MARK: Engine

    @ObservationIgnored let client = ControlClient()
    @ObservationIgnored let receiver = UdpVideoReceiver()
    @ObservationIgnored let renderer = VideoRenderer()
    @ObservationIgnored let audio = AudioOutput()
    @ObservationIgnored let mic = MicCapture()
    @ObservationIgnored let camera = CameraStreamer()
    @ObservationIgnored let macKeys = MacKeyRow()
    @ObservationIgnored private lazy var clipboardSync = ClipboardSync { [weak self] text in
        self?.client.sendClipboard(text) ?? false
    }
    @ObservationIgnored private let discovery = MacDiscovery()
    @ObservationIgnored private let store = PairedMacsStore.shared
    @ObservationIgnored private var request: ConnectRequest?
    /// Kept in memory only, for reconnects within this run (never written to disk).
    @ObservationIgnored private var secret = ""
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var transport: TransportMode = .udp
    @ObservationIgnored private var videoConfigAt: Date?
    @ObservationIgnored private var udpBytesAtConfig = 0
    @ObservationIgnored private var tcpBytes = 0
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var statsLast = (time: Date(), frames: 0, bytes: 0)
    @ObservationIgnored private var sessionHost: (id: Data, name: String)?
    @ObservationIgnored private var didAttemptAutoConnect = false

    init() {
        saved = store.savedMacs
        manualHosts = store.manualHosts
        hostAliases = store.aliases
        autoConnect = store.autoConnect
        currentFps = settings.fps
        currentBitrateKbps = settings.bitrateKbps

        client.pairingKeys = store
        store.onAuthenticated = { [weak self] hostId, name, _ in
            DispatchQueue.main.async { self?.sessionHost = (hostId, name) }
        }
        discovery.onChange = { [weak self] list in self?.discovered = list }
        discovery.onError = { [weak self] error in self?.discoveryError = error }
        renderer.onKeyframeNeeded = { [weak self] in self?.client.requestIdr(lastGoodSeq: 0) }
        renderer.onFirstFrame = { [weak self] in self?.firstFrameShown = true }
        receiver.onFrame = { [weak self] frame in
            self?.renderer.submit(frame.data, ptsUs: frame.ptsUs, keyframe: frame.keyframe)
        }
        receiver.onKeyframeNeeded = { [weak self] seq in self?.client.requestIdr(lastGoodSeq: seq) }
        receiver.onAudioFrame = { [weak self] frame in self?.audio.enqueue(frame) }
        mic.onFrame = { [weak self] frame in self?.client.sendMicFrame(frame) }
        mic.onState = { [weak self] state in
            self?.micActive = state == .active
            self?.client.sendMicStatus(state)
        }
        camera.onFrame = { [weak self] frame in
            guard let self else { return }
            if !self.client.sendCameraFrame(frame) { self.camera.requestKeyframe() }
        }
        camera.onStatus = { [weak self] status in
            self?.client.sendCameraStatus(status)
            DispatchQueue.main.async { self?.cameraActive = status.state == .active }
        }
        remote.client = client
    }

    var touchDrivesMac: Bool { settings.touchControl && inputState.acceptsInput }
    var hostTakesHardwareKeys: Bool { hostFeatures.contains(.hardwareKeyboard) }
    var hostIsWindows: Bool { hostFeatures.contains(.windowsHost) }
    var keyboardActive: Bool { touchDrivesMac && settings.keyboardEnabled }

    // MARK: Host directory helpers

    func displayName(of mac: SavedMac) -> String {
        HostDirectory.resolveDisplayName(hostIdHex: mac.id, fallbackName: mac.name, aliases: hostAliases)
    }

    func discoveredMatch(for mac: SavedMac) -> DiscoveredMac? {
        discovered.first { found in
            if let id = found.hostId, !id.isEmpty, id.caseInsensitiveCompare(mac.id) == .orderedSame {
                return true
            }
            return found.name.caseInsensitiveCompare(mac.name) == .orderedSame
        }
    }

    func isActiveSession(for mac: SavedMac) -> Bool {
        guard phase != .idle else { return false }
        if let activeId = sessionHost.map({ DevicePairing.hex($0.id) }) {
            return activeId.caseInsensitiveCompare(mac.id) == .orderedSame
        }
        return request?.savedId?.caseInsensitiveCompare(mac.id) == .orderedSame
    }

    func status(of mac: SavedMac) -> HostDirectory.Status {
        HostDirectory.statusOf(
            connected: isActiveSession(for: mac),
            discoveredOnLan: discoveredMatch(for: mac) != nil,
            kind: mac.lastKind
        )
    }

    func matchesAnyPaired(_ found: DiscoveredMac) -> Bool {
        saved.contains { mac in
            if let id = found.hostId, !id.isEmpty, id.caseInsensitiveCompare(mac.id) == .orderedSame {
                return true
            }
            return found.name.caseInsensitiveCompare(mac.name) == .orderedSame
        }
    }

    func setAutoConnect(_ enabled: Bool) {
        autoConnect = enabled
        store.setAutoConnect(enabled)
    }

    func renamePaired(_ mac: SavedMac, alias: String) {
        hostAliases = HostDirectory.withAlias(hostAliases, hostIdHex: mac.id, rawAlias: alias)
        store.setAliases(hostAliases)
    }

    func forget(_ mac: SavedMac) {
        store.remove(id: mac.id)
        saved = store.savedMacs
        hostAliases = store.aliases
    }

    func saveManualHost(label: String, address: String, port: UInt16, mode: ConnectMode) {
        let cleaned = mode == .wss && !address.contains("://") ? "wss://\(address)" : address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ep = Endpoint.parse(cleaned, defaultPort: mode == .wss ? 443 : port) else {
            message = "Enter a valid host address before saving."
            return
        }
        let hostString = ep.tunnel?.urlString ?? ep.host
        let entryLabel = HostDirectory.normalizeAlias(label).isEmpty ? ep.displayHost : HostDirectory.normalizeAlias(label)
        store.upsertManualHost(SavedManualHost(
            label: entryLabel,
            host: hostString,
            port: ep.port,
            remotePreset: mode == .remote || mode == .wss
        ))
        manualHosts = store.manualHosts
        toast = "Saved \(entryLabel)."
    }

    func renameManualHost(_ host: SavedManualHost, label: String) {
        var updated = host
        let cleaned = HostDirectory.normalizeAlias(label)
        updated.label = cleaned.isEmpty ? host.host : cleaned
        store.upsertManualHost(updated)
        manualHosts = store.manualHosts
    }

    func removeManualHost(_ host: SavedManualHost) {
        store.removeManualHost(id: host.id)
        manualHosts = store.manualHosts
    }

    // MARK: Discovery

    func startDiscovery() {
        discoveryError = nil
        discovery.start()
        if !didAttemptAutoConnect, autoConnect, let last = saved.first, phase == .idle {
            didAttemptAutoConnect = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, self.phase == .idle, self.autoConnect else { return }
                self.connect(to: last)
            }
        }
    }

    func stopDiscovery() { discovery.stop() }

    // MARK: Connecting

    /// A host found over Bonjour: with a stored key it connects at once, else asks for the PIN.
    func connect(to mac: DiscoveredMac) {
        guard let host = mac.host, let port = mac.port else {
            toast = "Address for \(mac.name) is still resolving. Try again in a moment."
            return
        }
        let route = ControlClient.Route(endpoint: Endpoint(host: host, port: port), tcp: settings.preferTcp, remote: false)
        let request = ConnectRequest(routes: [route], savedId: mac.hostId, displayName: mac.name)
        if let id = mac.hostId, store.hasKey(forHostIdHex: id) {
            start(request, secret: "")
        } else {
            pinPrompt = request
        }
    }

    func connect(to mac: SavedMac) {
        var routes = mac.routes.compactMap(route(from:))
        // If Bonjour sees the host on LAN, try its current LAN address first.
        if let found = discoveredMatch(for: mac), let host = found.host, let port = found.port {
            let lanRoute = ControlClient.Route(endpoint: Endpoint(host: host, port: port), tcp: settings.preferTcp, remote: false)
            routes.removeAll { $0.endpoint == lanRoute.endpoint }
            routes.insert(lanRoute, at: 0)
        }
        guard !routes.isEmpty else {
            infoMessage = "No address saved for \(displayName(of: mac)). Enter its address below or scan its QR code."
            return
        }
        let request = ConnectRequest(routes: routes, savedId: mac.id, displayName: displayName(of: mac), remotePreset: mac.remotePreset)
        if store.hasKey(forHostIdHex: mac.id) {
            start(request, secret: "")
        } else {
            pinPrompt = request
        }
    }

    /// Manual host saved without a pairing key.
    func connect(to manual: SavedManualHost) {
        let ep = Endpoint.parse(manual.host, defaultPort: manual.port) ?? Endpoint(host: manual.host, port: manual.port)
        let isTcp = settings.preferTcp || ep.useWebSocket || manual.mode == .usb
        let route = ControlClient.Route(endpoint: ep, tcp: isTcp, remote: manual.remotePreset || ep.useWebSocket)
        pinPrompt = ConnectRequest(routes: [route], savedId: nil, displayName: manual.label, remotePreset: manual.remotePreset)
    }

    /// Address typed by hand.
    func connectManually(address: String, port: UInt16 = ProtocolConstants.defaultPort, mode: ConnectMode, secret: String) {
        let trimmed = mode == .usb && address.trimmingCharacters(in: .whitespaces).isEmpty ? "127.0.0.1" : address
        let raw = mode == .wss && !trimmed.contains("://") ? "wss://\(trimmed)" : trimmed
        let defaultPort: UInt16 = mode == .wss ? 443 : port
        guard let endpoint = Endpoint.parse(raw, defaultPort: defaultPort) else {
            message = "Invalid host address or WebSocket URL."
            return
        }
        settings.lastHost = mode == .usb ? "127.0.0.1" : address
        settings.lastPort = endpoint.port
        settings.lastMode = mode
        let useTcp = settings.preferTcp || mode == .wss || mode == .usb || endpoint.isLoopback
        let isRemote = mode == .remote || mode == .wss
        if mode == .wss {
            settings.fps = 30
            settings.bitrateKbps = 1_000
            settings.audio = false
        }
        let route = ControlClient.Route(endpoint: endpoint, tcp: useTcp, remote: isRemote)
        start(ConnectRequest(routes: [route], savedId: nil, displayName: endpoint.displayHost, remotePreset: isRemote), secret: secret)
    }

    /// Scanned `revdesk://connect?…` code: tries every route it lists, in order.
    func connect(qr text: String) -> Bool {
        guard let payload = QrPayload.decodeURI(text) else { return false }
        let routes = payload.routes.compactMap { r -> ControlClient.Route? in
            switch r.mode {
            case .usb:
                return ControlClient.Route(endpoint: Endpoint(host: r.host, port: r.port), tcp: true, remote: false)
            case .wss:
                return TunnelConfig.parseTunnelUrl(r.host).map {
                    ControlClient.Route(endpoint: Endpoint(tunnel: $0), tcp: true, remote: true)
                }
            case .lan:
                return ControlClient.Route(endpoint: Endpoint(host: r.host, port: r.port), tcp: settings.preferTcp, remote: false)
            case .remote:
                return ControlClient.Route(endpoint: Endpoint(host: r.host, port: r.port), tcp: true, remote: true)
            }
        }
        guard !routes.isEmpty else {
            message = "This QR code has no usable route for iPhone/iPad."
            return true
        }
        let onlyUsb = payload.routes.allSatisfy { $0.mode == .usb }
        if onlyUsb {
            toast = "QR contains USB loopback (127.0.0.1). On iPhone/iPad this requires a local port forward."
        }
        start(ConnectRequest(routes: routes, savedId: nil, displayName: routes[0].endpoint.displayHost,
                             remotePreset: routes[0].remote), secret: payload.secret)
        return true
    }

    func answerPinPrompt(_ pin: String) {
        guard let request = pinPrompt else { return }
        pinPrompt = nil
        start(request, secret: pin)
    }

    private func route(from saved: SavedMac.SavedRoute) -> ControlClient.Route? {
        switch saved.mode.lowercased() {
        case "wss":
            return TunnelConfig.parseTunnelUrl(saved.host).map {
                ControlClient.Route(endpoint: Endpoint(tunnel: $0), tcp: true, remote: true)
            }
        case "usb":
            return ControlClient.Route(endpoint: Endpoint(host: saved.host, port: saved.port), tcp: true, remote: false)
        case "remote":
            return ControlClient.Route(endpoint: Endpoint(host: saved.host, port: saved.port), tcp: true, remote: true)
        default:
            return ControlClient.Route(endpoint: Endpoint(host: saved.host, port: saved.port), tcp: settings.preferTcp, remote: false)
        }
    }

    private func start(_ request: ConnectRequest, secret: String) {
        message = nil
        infoMessage = nil
        self.request = request
        self.secret = secret
        sessionHost = nil
        firstFrameShown = false
        hudVisible = false
        stats = Stats()
        currentFps = settings.fps
        currentBitrateKbps = settings.bitrateKbps
        phase = .connecting("Connecting to \(request.displayName)…")
        renderer.reset()

        let udpPort: UInt16
        do {
            udpPort = try receiver.bind()
        } catch {
            udpPort = 0
        }
        let screen = UIScreen.main.nativeBounds.size
        let targetSize = settings.resolutionPreset.size
            ?? DisplayPreset.resolveClientSize(width: Int(screen.width), height: Int(screen.height))
        var caps: ClientCapabilities = [.audio]
        if settings.touchControl { caps.formUnion([.touchInput, .inputLock, .swipeTracking, .hardwareKeyboard]) }
        if settings.microphone { caps.insert(.microphone) }
        var ext: ClientCapabilitiesExt = []
        if settings.camera { ext.insert(.camera) }
        if settings.clipboard { ext.insert(.clipboard) }
        if settings.remoteAccess { ext.insert(.remoteAccess) }
        let options = ControlClient.Options(
            routes: request.routes.map {
                ControlClient.Route(endpoint: $0.endpoint, tcp: $0.tcp || udpPort == 0, remote: $0.remote)
            },
            secret: secret, udpPort: udpPort,
            width: UInt16(targetSize.width),
            height: UInt16(targetSize.height),
            fps: currentFps, bitrateKbps: currentBitrateKbps,
            capabilities: caps, capabilitiesExt: ext)
        do {
            try client.connect(options, delegate: self)
            UIApplication.shared.isIdleTimerDisabled = true
            startTicker()
        } catch {
            phase = .idle
            message = "\(error)"
        }
    }

    /// Ends the session for good (the user's choice).
    func disconnect(_ text: String? = nil) {
        suspended = false
        stopSession()
        // Suspended sessions keep terminals to reattach; leaving for good drops them.
        remote.clearAllTerminals()
        request = nil
        secret = ""
        phase = .idle
        message = text
    }

    private func stopSession() {
        clipboardSync.setLinkUp(false)
        client.disconnect()
        receiver.stop()
        audio.stop()
        mic.stop()
        camera.stop()
        remote.reset()
        macKeys.clear()
        macKeyRowRevision &+= 1
        ticker?.invalidate()
        ticker = nil
        keyboardBarVisible = false
        lockState = .unavailable
        hostFeatures = []
        inputState = .unavailable
        clipboardToMac = false
        zoomScale = 1.0
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Same host, new transport (UDP did not arrive): keep the request and secret.
    private func restart(with next: ConnectRequest) {
        let keep = secret
        stopSession()
        start(next, secret: keep)
    }

    // MARK: App lifecycle

    /// iOS suspends apps in the background: leave cleanly and reconnect on return.
    func enteredBackground() {
        guard request != nil, phase != .idle else { return }
        suspended = true
        stopSession()
        phase = .connecting("Reconnecting when RevDesk reopens")
    }

    func becameActive() {
        if suspended, let request {
            suspended = false
            start(request, secret: secret)
        }
        sendClipboardIfChanged()
    }

    // MARK: Controls

    func setAudio(_ on: Bool) {
        settings.audio = on
        guard phase == .streaming else { return }
        if on && audioState != .unavailable {
            audio.start()
            client.sendSetAudio(true)
        } else {
            client.sendSetAudio(false)
            audio.stop()
        }
    }

    func setLock(_ locked: Bool) { client.sendSetInputLock(locked) }

    func setTrackpadMode(_ trackpad: Bool) {
        settings.trackpadMode = trackpad
        toast = trackpad
            ? "Trackpad mode: drag anywhere with one finger to move the pointer."
            : "Touch mode: tap or drag directly on the display."
    }

    func setKeyboardEnabled(_ enabled: Bool) {
        settings.keyboardEnabled = enabled
        if !enabled { closeKeyboardBar() }
    }

    func closeKeyboardBar() {
        keyboardBarVisible = false
        macKeys.clear()
        macKeyRowRevision &+= 1
    }

    func setZoomEnabled(_ enabled: Bool) {
        settings.zoom = enabled
        if !enabled { onZoomReset?() }
        toast = enabled
            ? "Pinch to zoom is on. Pinch with two fingers to zoom."
            : "Zoom is off. Display reset to 1.0×."
    }

    func stepZoom(_ delta: CGFloat) {
        guard settings.zoom else { return }
        onZoomStep?(delta)
    }

    func resetZoom() {
        onZoomReset?()
    }

    func setResolutionPreset(_ preset: DisplayPreset) {
        settings.resolutionPreset = preset
    }

    func setFps(_ fps: UInt8) {
        currentFps = fps
        settings.fps = fps
        client.updateParams(fps: currentFps, bitrateKbps: currentBitrateKbps)
    }

    func cycleFps() {
        let options = AppSettings.fpsOptions
        let idx = options.firstIndex(of: currentFps) ?? options.count - 1
        setFps(options[(idx + 1) % options.count])
    }

    func setBitrate(_ kbps: UInt16) {
        currentBitrateKbps = kbps
        settings.bitrateKbps = kbps
        client.updateParams(fps: currentFps, bitrateKbps: currentBitrateKbps)
    }

    func cycleBitrate() {
        let options = AppSettings.bitrateOptionsKbps
        let idx = options.firstIndex(of: currentBitrateKbps) ?? options.count - 1
        setBitrate(options[(idx + 1) % options.count])
    }

    // MARK: Mac key row (sticky modifiers + direct typing)

    func tapModifier(_ modifier: MacKeyRow.Modifier) {
        macKeys.tap(modifier)
        macKeyRowRevision &+= 1
    }

    func sendMacKey(_ keyCode: UInt16, extra: HardwareKeyModifiers = []) {
        guard touchDrivesMac, hostTakesHardwareKeys else { return }
        for press in macKeys.tap(keyCode: keyCode, extra: extra) {
            client.sendHardwareKey(InputHardwareKeyPayload(
                down: press.down, isRepeat: false, keyCode: press.keyCode, modifiers: press.modifiers
            ))
        }
        macKeyRowRevision &+= 1
    }

    func sendTypedDirect(_ text: String) {
        guard touchDrivesMac else { return }
        var plain = ""
        for ch in text {
            if macKeys.anyArmed, let mapping = MacKeyRow.key(for: ch) {
                if !plain.isEmpty {
                    client.sendText(plain, submitEnter: false)
                    plain.removeAll(keepingCapacity: true)
                }
                sendMacKey(mapping.code, extra: mapping.needsShift ? .shift : [])
            } else {
                plain.append(ch)
            }
        }
        if !plain.isEmpty { client.sendText(plain, submitEnter: false) }
    }

    // MARK: Clipboard

    /// Sends the device's clipboard text to the host (explicit user action).
    func sendClipboard() {
        let result = clipboardSync.sendNow(UIPasteboard.general.string)
        switch result {
        case .sent:
            toast = "Copied to host clipboard."
            clipboardSync.recordBaseline(changeCount: UIPasteboard.general.changeCount)
        case .notReady:
            toast = "Connect to the host first."
        case .oldHost:
            toast = "Update RevDesk on the host to receive clipboard text."
        case .switchedOff:
            toast = "Host is not accepting clipboard text. Enable \"Tablet clipboard to Mac\" in RevDesk on the host."
        case .tooLong:
            toast = "Text is too long for the host clipboard."
        case .empty:
            toast = "Clipboard does not contain text."
        case .same:
            toast = "Already copied to host."
        }
    }

    /// Back in RevDesk after copying elsewhere: only checks `hasStrings` before reading,
    /// avoiding unnecessary iOS paste prompts when clipboard is empty or unchanged.
    private func sendClipboardIfChanged() {
        let board = UIPasteboard.general
        guard clipboardSync.isReady, phase == .streaming, board.hasStrings,
              clipboardSync.isNewClip(changeCount: board.changeCount) else { return }
        if case .sent = clipboardSync.offer(board.string) {
            toast = "Clipboard sent to host."
        }
    }

    func openRemote() {
        guard remote.allowed else { return }
        hudVisible = false
        closeKeyboardBar()
        remote.isShowing = true
        client.sendSetVideoPaused(true)
    }

    func closeRemote() {
        remote.isShowing = false
        client.sendSetVideoPaused(false)
        client.requestIdr(lastGoodSeq: 0)
    }

    // MARK: Ticker (HUD numbers, UDP silence)

    private func startTicker() {
        ticker?.invalidate()
        statsLast = (Date(), renderer.framesShown, receiver.bytesReceived + tcpBytes)
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        let now = Date()
        let frames = renderer.framesShown
        let bytes = receiver.bytesReceived + tcpBytes
        let seconds = max(0.001, now.timeIntervalSince(statsLast.time))
        stats.fps = Double(frames - statsLast.frames) / seconds
        stats.mbps = Double(bytes - statsLast.bytes) * 8 / seconds / 1_000_000
        stats.dropped = renderer.framesDropped
        stats.gaps = receiver.gapCount
        statsLast = (now, frames, bytes)
        checkUdpSilence()
    }

    /// VIDEO_CONFIG arrived but no UDP datagram followed: UDP is blocked, switch to TCP.
    private func checkUdpSilence() {
        guard let request, let configAt = videoConfigAt, transport == .udp, !remote.isShowing else { return }
        let limit: TimeInterval = (client.currentRoute?.remote ?? false) ? 6 : 3
        guard Date().timeIntervalSince(configAt) >= limit, receiver.bytesReceived <= udpBytesAtConfig else { return }
        toast = "UDP packets did not arrive. Switching to TCP."
        restart(with: request.withTcp())
    }

    private func rememberMac() {
        guard let request, let route = client.currentRoute else { return }
        let mode: String
        if route.endpoint.useWebSocket {
            mode = "wss"
        } else if route.endpoint.isLoopback {
            mode = "usb"
        } else if route.remote {
            mode = "remote"
        } else {
            mode = "lan"
        }
        let host = route.endpoint.tunnel?.urlString ?? route.endpoint.host
        let entry = SavedMac.SavedRoute(mode: mode, host: host, port: route.endpoint.port)
        let id = sessionHost.map { DevicePairing.hex($0.id) } ?? request.savedId ?? "\(host):\(route.endpoint.port)"
        let name = sessionHost?.name ?? request.displayName
        let existing = saved.first { $0.id == id }
        var routes = existing?.routes ?? []
        routes.removeAll { $0 == entry }
        routes.insert(entry, at: 0)
        // Preserve preferred QR order when multiple routes are saved (usb, lan, remote, wss)
        let order = ["usb": 0, "lan": 1, "remote": 2, "wss": 3]
        routes.sort { (order[$0.mode] ?? 9) < (order[$1.mode] ?? 9) }
        store.save(SavedMac(
            id: id,
            name: name,
            routes: Array(routes.prefix(4)),
            lastUsed: Date(),
            pairedAt: existing?.pairedAt ?? Date(),
            remotePreset: route.remote
        ))
        saved = store.savedMacs
    }
}

// MARK: - ControlClientDelegate (control thread)

extension SessionModel: ControlClientDelegate {
    nonisolated func controlClient(_ client: ControlClient, stateChanged state: ControlClient.State, detail: String) {
        DispatchQueue.main.async { [self] in
            guard request != nil, !suspended else { return }
            switch state {
            case .connecting: phase = .connecting("Connecting to \(detail)…")
            case .authenticating: phase = .connecting("Authenticating…")
            case .connected:
                phase = .streaming
                stats.transport = detail
            case .reconnecting:
                phase = .connecting("Disconnected: \(detail)")
                firstFrameShown = false
            case .stopped:
                disconnect("Connection stopped.")
            }
        }
    }

    nonisolated func controlClient(_ client: ControlClient, authenticated session: AuthOkPayload, hostAddress: String?) {
        renderer.reset()
        if session.transport == .udp {
            try? receiver.start(sessionId: session.sessionId, host: hostAddress)
        } else {
            receiver.stop()
        }
        DispatchQueue.main.async { [self] in
            clipboardSync.setLinkUp(true)
            remote.onConnected()
            transport = session.transport
            videoConfigAt = nil
            videoSize = CGSize(width: Int(session.width), height: Int(session.height))
            inputState = session.inputState
            audioState = session.audioState
            lockState = .unavailable
            hostFeatures = []
            mic.stop()
            camera.stop()
            if settings.audio && audioState != .unavailable {
                audio.start()
                self.client.sendSetAudio(true)
            } else {
                audio.stop()
            }
            if let route = self.client.currentRoute, route.remote, currentFps > 30 {
                // Across the internet, cap initial stream to 30 fps / ≤ 1.5 Mbps.
                currentFps = 30
                currentBitrateKbps = min(currentBitrateKbps, 1_500)
                self.client.updateParams(fps: currentFps, bitrateKbps: currentBitrateKbps)
            }
            rememberMac()
        }
    }

    nonisolated func controlClient(_ client: ControlClient, videoConfig: VideoConfigPayload) {
        renderer.setParameterSets(videoConfig)
        let bytes = receiver.bytesReceived
        DispatchQueue.main.async { [self] in
            udpBytesAtConfig = bytes
            videoConfigAt = Date()
        }
    }

    nonisolated func controlClient(_ client: ControlClient, tcpVideoFrame data: Data, seq: UInt32, ptsUs: UInt64, keyframe: Bool) {
        renderer.submit(data, ptsUs: ptsUs, keyframe: keyframe)
        DispatchQueue.main.async { [self] in tcpBytes += data.count }
    }

    nonisolated func controlClient(_ client: ControlClient, rttMs: Int) {
        DispatchQueue.main.async { [self] in stats.rttMs = rttMs }
    }

    nonisolated func controlClient(_ client: ControlClient, fatalError reason: AuthFailReason?, message: String) {
        DispatchQueue.main.async { [self] in
            if reason == .badPin, let request { pinPrompt = request }
            disconnect(message)
        }
    }

    nonisolated func controlClient(_ client: ControlClient, inputState: InputState) {
        DispatchQueue.main.async { [self] in self.inputState = inputState }
    }

    nonisolated func controlClient(_ client: ControlClient, audioState: AudioState) {
        DispatchQueue.main.async { [self] in
            self.audioState = audioState
            if audioState == .unavailable || !settings.audio { audio.stop() } else if audioState == .active { audio.start() }
        }
    }

    nonisolated func controlClient(_ client: ControlClient, tcpAudioFrame: Data) {
        audio.enqueue(tcpAudioFrame)
    }

    nonisolated func controlClientShowKeyboard(_ client: ControlClient) {
        DispatchQueue.main.async { [self] in
            if keyboardActive && GCKeyboard.coalesced == nil && !keyboardBarVisible {
                keyboardBarVisible = true
            }
        }
    }

    nonisolated func controlClient(_ client: ControlClient, inputLock: InputLockStatusPayload) {
        DispatchQueue.main.async { [self] in
            let previous = lockState
            lockState = inputLock.state
            if let text = Self.lockMessage(previous: previous, state: inputLock.state, reason: inputLock.reason) { toast = text }
        }
    }

    nonisolated func controlClient(_ client: ControlClient, inputFeatures: HostInputFeatures) {
        DispatchQueue.main.async { [self] in hostFeatures = inputFeatures }
    }

    nonisolated func controlClient(_ client: ControlClient, micRequest enabled: Bool) {
        DispatchQueue.main.async { [self] in enabled ? mic.start() : mic.stop() }
    }

    nonisolated func controlClient(_ client: ControlClient, cameraRequest: CameraRequestPayload) {
        DispatchQueue.main.async { [self] in cameraRequest.enabled ? camera.start(cameraRequest) : camera.stop() }
    }

    nonisolated func controlClient(_ client: ControlClient, remoteMessage type: ControlMessageType, payload: Data) {
        DispatchQueue.main.async { [self] in remote.handle(type, payload) }
    }

    nonisolated func controlClient(_ client: ControlClient, clipboardFromTablet: Bool) {
        DispatchQueue.main.async { [self] in
            clipboardToMac = clipboardFromTablet
            clipboardSync.onStatus(fromTablet: clipboardFromTablet)
            if clipboardFromTablet {
                clipboardSync.recordBaseline(changeCount: UIPasteboard.general.changeCount)
            }
        }
    }

    static func lockMessage(previous: InputLockState, state: InputLockState, reason: InputLockReason) -> String? {
        switch state {
        case .locked:
            if previous == .lockedKeyboardOpen { return "Secure Input ended. The Mac keyboard is locked again." }
            if previous.isLocked { return nil }
            return "Mac locked: the Mac keyboard and trackpad are disabled. Press Ctrl+C on the Mac or tap the lock badge to unlock."
        case .lockedKeyboardOpen:
            if previous == .lockedKeyboardOpen { return nil }
            return "Mac locked with Secure Input active. Keyboard stays available; trackpad stays locked. Unlock here or click the Mac trackpad 5 times."
        case .unlocked:
            if reason == .tapFailed { return "Could not lock the Mac. Check RevDesk's Accessibility permission on the Mac." }
            guard previous.isLocked else { return nil }
            switch reason {
            case .macShortcut: return "Mac unlocked from the Mac (Ctrl+C)."
            case .macClicks: return "Mac unlocked from the Mac (5 trackpad clicks)."
            case .menuBar: return "Mac unlocked from the RevDesk menu bar."
            default: return "Mac unlocked."
            }
        case .unavailable:
            return previous.isLocked || previous == .unlocked ? "Locking the Mac requires tablet touch control." : nil
        }
    }
}
