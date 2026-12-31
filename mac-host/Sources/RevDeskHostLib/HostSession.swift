import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOKit.pwr_mgt
import Network
import RevDeskCore

public struct HostConfiguration {
    public var port: UInt16
    public var width: Int
    public var height: Int
    public var defaultFps: Int
    public var defaultBitrateKbps: Int
    /// < 0 keeps the virtual display for the whole run; >= 0 releases it that many seconds after
    /// the tablet disconnects (macOS 27 may then ask "Extend or Mirror?" again on the next connect).
    public var graceSeconds: Int
    public var pin: String
    public var hiDPI: Bool
    public var serviceName: String
    /// Stream a synthetic moving pattern instead of a virtual display: checks Wi-Fi, decoder and
    /// latency on the tablet without capturing any screen (and without macOS' Extend prompt).
    public var testPattern = false
    /// Let touches on the tablet click, drag and scroll on the Mac (needs Accessibility).
    public var inputEnabled = true
    /// Wider timeouts, inflight window, and stricter rate limit for cross-network / VPN links.
    public var remoteMode = false
    /// Optional Cloudflare Tunnel mode (`wss://` over TCP 443 via `cloudflared` → loopback WS).
    public var tunnelMode: TunnelMode = .off
    /// Local loopback WebSocket port (defaults to `port + 1` when `tunnelMode != .off`).
    public var tunnelPort: UInt16?
    /// Named Tunnel token passed only in memory to `cloudflared`'s `TUNNEL_TOKEN` environment.
    public var tunnelToken: String?
    /// Fixed relay address for a Quick Tunnel (`cloudflare-relay/`): each new trycloudflare.com
    /// hostname is registered with it, and the relay's `wss://` address is what the tablet is shown.
    public var tunnelRelay: TunnelRelayConfig?
    /// Let a remembered tablet browse the home folder and open a terminal (the "File & Terminal"
    /// page). Off by default; `setRemoteAccessEnabled` changes it while running.
    public var remoteAccessEnabled = false
    /// The folder the tablet's file manager sees (default: the user's home). Tests point it elsewhere.
    public var remoteRoot: URL?
    /// Put text copied on the tablet on the Mac's clipboard (the "Tablet clipboard to Mac" switch).
    /// On by default; `setClipboardFromTabletEnabled` changes it while running.
    public var clipboardFromTabletEnabled = true
    /// Mirror by default: as soon as the virtual display exists, the tablet shows a copy of the Mac
    /// (Mac keeps its resolution) instead of waiting for Extend / Share entire screen. The user can
    /// still switch to Extend afterwards in Control Center or System Settings.
    public var mirrorByDefault = false
    /// Optional USB cable bridge (`adb reverse tcp:<port> tcp:<port>`) alongside existing listeners.
    public var usbEnabled = false
    /// Optional Android device serial when multiple devices are connected via USB.
    public var usbSerial: String?
    /// Adapt virtual display resolution to the connecting tablet's advertised dimensions.
    public var matchClientResolution = false
    /// Prefer H.264 High Profile and quality-oriented VideoToolbox encoding for sharper text.
    public var sharpQuality = false
    /// Remembered tablets (pairing without PIN). nil keeps the host PIN-only.
    public var pairedDevices: PairedDeviceStore?
    /// Let the tablet turn on the Mac's sound on its speaker (it still has its own Audio button).
    public var systemAudioEnabled = true
    /// Ask the tablet for its microphone and play it into the "RevDesk Mic" virtual input.
    public var micEnabled = false
    /// Ask the tablet for its camera and show it in the Mac's "Tablet Camera" window.
    public var cameraEnabled = false
    public var cameraFacing: CameraFacing = .front
    /// Where else the camera goes besides the window: "RevDesk Camera" as the camera extension
    /// (only builds that carry it; otherwise the host never looks it up in CoreMediaIO) and/or as
    /// the DAL plug-in.
    public var virtualCameraTargets: VirtualCameraSink.Targets = []

    public init(
        port: UInt16, width: Int, height: Int, defaultFps: Int, defaultBitrateKbps: Int,
        graceSeconds: Int, pin: String, hiDPI: Bool, serviceName: String,
        testPattern: Bool = false, inputEnabled: Bool = true, remoteMode: Bool = false,
        tunnelMode: TunnelMode = .off, tunnelPort: UInt16? = nil, tunnelToken: String? = nil,
        usbEnabled: Bool = false, usbSerial: String? = nil
    ) {
        self.port = port
        self.width = width
        self.height = height
        self.defaultFps = defaultFps
        self.defaultBitrateKbps = defaultBitrateKbps
        self.graceSeconds = graceSeconds
        self.pin = pin
        self.hiDPI = hiDPI
        self.serviceName = serviceName
        self.testPattern = testPattern
        self.inputEnabled = inputEnabled
        self.remoteMode = remoteMode
        self.tunnelMode = tunnelMode
        self.tunnelPort = tunnelPort
        self.tunnelToken = tunnelToken
        self.usbEnabled = usbEnabled
        self.usbSerial = usbSerial
    }
}

/// Snapshot pushed to the menu bar app on the main queue whenever state or stream metrics change.
public struct HostStatus: Equatable, Sendable {
    public var running: Bool = false
    public var displayOnline: Bool = false
    public var displayDescription: String = ""
    public var clientIP: String?
    public var transport: TransportMode?
    public var targetFps: Int = 0
    public var bitrateKbps: Int = 0
    public var actualFps: Int = 0
    public var actualKbps: Int = 0
    public var encodeMs: Double = 0
    public var abortedFrames: Int = 0
    public var inputState: InputState = .unavailable
    /// Whether the Mac's own keyboard and trackpad are locked while the tablet drives the Mac.
    public var inputLock: InputLockState = .unavailable
    public var localNetworkBlocked: Bool = false
    public var tunnelState: CloudflareTunnelManager.State = .stopped
    public var usbState: UsbBridgeManager.State = .stopped
    /// Hex id of the remembered tablet that is connected right now, if any.
    public var activeDeviceId: String?
    /// "USB", "LAN", "VPN" or "WSS" for the connected tablet.
    public var activeConnection: String?
    /// The connected tablet's microphone; nil when no tablet is connected or its app cannot send one.
    public var tabletMic: MicState?
    /// The connected tablet's camera; nil when no tablet is connected or its app cannot send one.
    public var tabletCamera: CameraStatusPayload?
    /// "RevDesk Camera", which carries the tablet camera into Discord, Zoom and FaceTime.
    public var virtualCamera: VirtualCameraSink.State = .unavailable
    /// The Mac's sound is playing on the tablet right now.
    public var systemAudioActive = false
    /// Whether the connected tablet's app can send its clipboard; nil when no tablet is connected.
    public var tabletClipboard: Bool?
    /// The last text from the tablet that landed on the Mac's clipboard (how long, and when).
    public var lastClipboardFromTablet: TabletClipboard.Received?

    public init() {}
}

/// Orchestrates virtual display ↔ capture ↔ encoder ↔ network.
///
/// Threading: session state lives on the main queue (display APIs need it); frames are captured and
/// encoded on `videoQueue`; the control server runs on its own queue; encoder output arrives on a
/// VideoToolbox thread and only touches the lock-protected `target`.
public final class HostSession: ControlServerDelegate, @unchecked Sendable {
    /// Optional observers for the menu bar app (always invoked on the main queue).
    public var onStatus: ((HostStatus) -> Void)?
    /// When set, fatal errors are reported here instead of calling `exit(1)`.
    public var onFatalError: ((String) -> Void)?
    /// Called on the main queue whenever a connecting tablet selects a resolution in Auto mode.
    public var onClientResolution: ((Int, Int) -> Void)?

    private struct ActiveClient {
        let sessionId: UInt64
        let request: ClientRequest
        var stream: NegotiatedStream
    }

    private struct StreamTarget {
        let sessionId: UInt64
        let transport: TransportMode
        let audioEnabled: Bool
    }

    private let config: HostConfiguration
    private var display: VirtualDisplayManager
    private var activeWidth: Int
    private var activeHeight: Int
    private let server: ControlServer
    private let tunnel = CloudflareTunnelManager()
    private lazy var remoteAccess = RemoteAccessService(
        root: config.remoteRoot ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
    private var remoteAccessEnabled = false
    private lazy var tabletClipboard = TabletClipboard(enabled: config.clipboardFromTabletEnabled)
    /// The tablet is not showing the screen (its File & Terminal page, or RevDesk out of sight there):
    /// no video until it shows it again. The session itself stays.
    private var videoPaused = false
    /// The connected tablet is a remembered device (only those get files and a terminal).
    private var remoteDeviceKnown = false
    /// Until when a new display is turned into a mirror of the Mac by itself (`mirrorByDefault`).
    private var autoMirrorUntil: Date?
    private var lastAutoMirrorAttempt: Date?
    private static let autoMirrorWindow: TimeInterval = 20
    /// Bumped on every tunnel state change so a late relay answer for an older tunnel is ignored.
    private var relayGeneration = 0
    private let usbBridge = UsbBridgeManager()
    private let activeTunnelPort: UInt16?
    private let udpSender = UdpVideoSender()
    private let videoQueue = DispatchQueue(label: "revdesk.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "revdesk.audio", qos: .userInteractive)
    private let audioEncoder = AudioEncoder()
    private let injector: InputInjector
    private let inputLock = LocalInputLock()

    // Main-queue state.
    private var displayOnline = false
    private var client: ActiveClient?
    private var capture: ScreenCaptureService?
    /// The display the running capture records: the virtual one, or the Mac display it mirrors.
    private var captureDisplayID: CGDirectDisplayID?
    /// Watches how macOS uses the virtual display (Extend or mirror) while it is in use.
    private var arrangementWatch: DispatchSourceTimer?
    private var arrangement = DisplayArrangement.offline
    private var arrangementSteadyChecks = 0
    /// When the virtual display was last made afresh because macOS stopped using it.
    private var lastDisplayRemake: Date?
    private var audioRequested = false
    /// What the tablet last asked for with its Audio button, kept while the service is off.
    private var tabletWantsAudio = false
    private var micEnabled: Bool
    private let micPlayer = MicFeedPlayer()
    private var micPlayerFailed = false
    private var cameraEnabled: Bool
    private var cameraFacing: CameraFacing
    private let cameraQueue = DispatchQueue(label: "revdesk.camera")
    private let cameraFeed = CameraFeed()
    private let virtualCamera: VirtualCameraSink?
    /// cameraQueue's copy of the tablet's rotation, for the virtual camera.
    private var cameraRotation = 0
    /// Decoded-ready camera samples for the "Tablet Camera" window, on the main queue.
    public var onCameraSample: ((CMSampleBuffer) -> Void)?
    private var generation = 0
    private var graceWorkItem: DispatchWorkItem?
    private var powerAssertion: IOPMAssertionID = 0
    private var permissionTimer: DispatchSourceTimer?
    private var permissionRequested = false
    private var status = HostStatus()
    private var patternActive = false

    // videoQueue state.
    private var encoder: VideoEncoder?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastCaptureNs: UInt64 = 0
    private var lastEncodeNs: UInt64 = 0
    private var lastPtsUs: UInt64 = 0
    private var refinementsSent = 0
    private var keyframePending = false
    private let keyframeThrottle = IdrThrottle()
    private var ticker: DispatchSourceTimer?
    private var ticks = 0
    private var patternTimer: DispatchSourceTimer?
    private var patternPool: [CVPixelBuffer] = []
    private var patternIndex = 0
    private var flushTimer: DispatchSourceTimer?
    private var flushRemaining = 0
    private var streamFps = 60
    /// A screen change waits for the tablet's acknowledgements (see `ControlServer.videoPipeHasRoom`).
    private var encodeDeferred = false
    private var deferredSinceStats = 0
    private var idrRequestsSinceStats = 0

    // Encoder-thread state (guarded by targetLock).
    private let targetLock = NSLock()
    private var target: StreamTarget?
    /// Read on the control queue during negotiation, so it sits behind targetLock too.
    private var systemAudioAllowed: Bool
    private var nextFrameSeq: UInt32 = 0
    /// After a frame is lost the tablet cannot decode anything until the next IDR, so P-frames are
    /// not even sent: that bandwidth goes to the keyframe instead.
    private var skipUntilKeyframe = false
    private var warnedLocalNetwork = false

    /// After the screen stops changing, re-encode the last frame a few times so the encoder can
    /// spend the idle bandwidth sharpening text that was blurred during motion.
    private static let refinementDelayNs: UInt64 = 120_000_000
    private static let refinementSpacingNs: UInt64 = 60_000_000
    private static let maxRefinements = 4
    /// The SM-T285's decoder, like many hardware decoders, outputs a frame only once the next one
    /// arrives. When the screen stops changing, the last change (a keystroke, the cursor's final
    /// position, a recovery keyframe) would wait on the tablet until the first idle refinement,
    /// 120 ms later. So the last frame is repeated as soon as no newer frame follows within about
    /// one frame interval, which pushes it out. Repeats of unchanged pixels are near-empty P-frames.
    private static let flushRepeats = 2
    private static let tickInterval: DispatchTimeInterval = .milliseconds(50)
    private static let statsEveryTicks = 100  // 5 s
    private static let arrangementInterval: DispatchTimeInterval = .milliseconds(500)
    /// The Mac displays' modes are noted only once the arrangement has held this many checks, so a
    /// mode macOS sets halfway through switching to a mirror is never taken for the Mac's own.
    private static let arrangementSettledChecks = 2
    /// Offline for this many checks in a row (2 s) means macOS stopped using the display; a single
    /// one is just macOS switching between Extend and mirror.
    private static let arrangementOfflineChecks = 4
    /// A display that macOS stopped using is made afresh at most this often; in between, RevDesk
    /// waits for the user's choice on the one it has, so no loop can form.
    private static let displayRemakeSpacing: TimeInterval = 60

    public init(config: HostConfiguration) {
        self.config = config
        activeWidth = config.width
        activeHeight = config.height
        micEnabled = config.micEnabled
        cameraEnabled = config.cameraEnabled
        cameraFacing = config.cameraFacing
        virtualCamera = config.virtualCameraTargets.isEmpty
            ? nil : VirtualCameraSink(targets: config.virtualCameraTargets)
        systemAudioAllowed = config.systemAudioEnabled
        status.targetFps = config.defaultFps
        status.bitrateKbps = config.defaultBitrateKbps
        injector = InputInjector(videoSize: CGSize(width: config.width, height: config.height))
        display = VirtualDisplayManager(
            name: "RevDesk SM-T285", width: config.width, height: config.height, refreshRate: 60, hiDPI: config.hiDPI)
        let resolvedTunnelPort: UInt16? = config.tunnelMode == .off
            ? nil
            : (config.tunnelPort ?? TunnelConfig.defaultTunnelPort(for: config.port))
        activeTunnelPort = resolvedTunnelPort
        server = ControlServer(
            port: config.port, pin: config.pin, serviceName: config.serviceName,
            txtRecord: Self.txtRecord(config),
            remoteMode: config.remoteMode || config.tunnelMode != .off,
            tunnelPort: resolvedTunnelPort,
            pairing: config.pairedDevices)
        inputLock.onChange = { [weak self] state, reason in self?.inputLockChanged(state, reason: reason) }
        injector.onTextInputFocused = { [weak self] in
            DispatchQueue.main.async {
                guard let self, let sessionId = self.client?.sessionId else { return }
                self.server.sendShowKeyboard(sessionId: sessionId)
            }
        }
    }

    /// Bonjour TXT. `id` is this Mac's pairing id (already sent in clear in CHALLENGE), so a paired
    /// tablet finds its Mac at whatever address DHCP gave it today instead of a stale saved IP.
    static func txtRecord(_ config: HostConfiguration) -> [String: String] {
        var txt = ["v": "\(ProtocolConstants.version)", "w": "\(config.width)", "h": "\(config.height)"]
        if let paired = config.pairedDevices { txt["id"] = DevicePairing.hex(paired.hostId) }
        return txt
    }

    // MARK: - Lifecycle (main queue)

    public func start() throws {
        dispatchPrecondition(condition: .onQueue(.main))
        server.delegate = self
        server.onFatalError = { [weak self] message in
            DispatchQueue.main.async { self?.reportFatalError(message) }
        }
        // The control server starts first so the tablet can connect while macOS asks about the display.
        try server.start()
        if let wsPort = activeTunnelPort {
            tunnel.onState = { [weak self] state in
                guard let self else { return }
                self.relayGeneration += 1
                if case .ready(let url) = state, let relay = self.config.tunnelRelay,
                   TunnelRelayConfig.quickTunnelHost(url) != nil {
                    self.status.tunnelState = .starting
                    self.emitStatus()
                    self.registerWithRelay(relay, quickTunnelUrl: url, attempt: 1, generation: self.relayGeneration)
                    return
                }
                self.status.tunnelState = state
                if case .failed(let message) = state { Log.error(message) }
                self.emitStatus()
                if case .ready = state { self.pushHostRoutes() }
            }
            // Only auto-replace a dropped Quick Tunnel when a fixed relay keeps the tablet's URL stable.
            tunnel.start(mode: config.tunnelMode, localPort: wsPort, token: config.tunnelToken,
                         recoverQuickTunnel: config.tunnelRelay != nil)
        }
        if config.usbEnabled {
            startUsbBridge()
        }
        remoteAccessEnabled = config.remoteAccessEnabled
        status.running = true
        status.displayDescription = config.testPattern ? "Test mode (no virtual display)" : "Waiting for virtual display…"
        emitStatus()
        if config.testPattern {
            displayOnline = true
            status.displayOnline = true
            emitStatus()
            Log.info("Test pattern mode: no virtual display and without recording the screen; tablet receives synthetic moving patterns.")
        } else {
            display.onTerminated = { [weak self] in self?.displayTerminated() }
            ensureDisplay()
        }

        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        ticker = timer
    }

    /// Turns the USB cable bridge on or off while the host keeps running. It only manages
    /// `adb reverse`, so LAN/VPN/WSS listeners, the PIN and a connected tablet are untouched.
    public func setUsbEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard status.running else { return }
        if enabled {
            startUsbBridge()
        } else {
            usbBridge.onState = nil
            usbBridge.stop()
            status.usbState = .stopped
            emitStatus()
            Log.info("USB cable disabled: adb reverse tcp: \(config.port) disabled.")
        }
    }

    /// Lets the tablet play the Mac's sound, or stops it, while the host keeps running.
    public func setSystemAudioEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        targetLock.lock()
        let changed = systemAudioAllowed != enabled
        systemAudioAllowed = enabled
        targetLock.unlock()
        guard changed, let client else { return }
        if enabled {
            // Back to what the tablet's own Audio button says.
            server.sendAudioStatus(.off, sessionId: client.sessionId)
            if tabletWantsAudio { updateAudioEnabled(true, sessionId: client.sessionId) }
        } else {
            let wanted = tabletWantsAudio
            if audioRequested { updateAudioEnabled(false, sessionId: client.sessionId) }
            tabletWantsAudio = wanted
            server.sendAudioStatus(.unavailable, sessionId: client.sessionId)
        }
    }

    /// The Mac's "Allow tablet files & terminal" switch, while the host keeps running.
    /// Turning it off ends the tablet's terminals and transfers at once.
    public func setRemoteAccessEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard enabled != remoteAccessEnabled else { return }
        remoteAccessEnabled = enabled
        Log.info(enabled ? "Tablet file and terminal access enabled." : "Tablet file and terminal access disabled.")
        remoteAccess.setAllowed(enabled && remoteDeviceKnown)
    }

    /// The Mac's "Tablet clipboard to Mac" switch, while the host keeps running. The connected tablet
    /// hears about it at once, so it stops (or starts) sending what it copies.
    public func setClipboardFromTabletEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard enabled != tabletClipboard.enabled else { return }
        tabletClipboard.setEnabled(enabled)
        Log.info(enabled ? "Tablet clipboard to Mac enabled." : "Clipboard tablet to Mac disabled.")
    }

    private func startClipboard(request: ClientRequest, sessionId: UInt64) {
        guard request.hello.capabilitiesExt.contains(.clipboard) else {
            tabletClipboard.sessionEnded()
            return
        }
        let server = self.server
        tabletClipboard.sessionStarted { frame in server.sendClipboard(frame, sessionId: sessionId) }
    }

    private func clipboardReceived(_ payload: Data, sessionId: UInt64) {
        guard client?.sessionId == sessionId, let received = tabletClipboard.handle(payload) else { return }
        status.lastClipboardFromTablet = received
        emitStatus()
        Log.info("The text from the tablet goes to the Mac clipboard (\(received.characters) character).")
    }

    private func startRemoteAccess(request: ClientRequest, sessionId: UInt64) {
        guard request.hello.capabilitiesExt.contains(.remoteAccess) else { return }
        let deviceId = request.identity.map { DevicePairing.hex($0.deviceId) }
        let known = request.identity.flatMap { config.pairedDevices?.key(for: $0.deviceId) } != nil
        remoteDeviceKnown = known
        let server = self.server
        remoteAccess.sessionStarted(deviceId: known ? deviceId : nil, allowed: remoteAccessEnabled && known) { frame in
            server.sendRemote(frame, sessionId: sessionId)
        }
    }

    private func setVideoPaused(_ paused: Bool, sessionId: UInt64) {
        guard client?.sessionId == sessionId, paused != videoPaused else { return }
        videoPaused = paused
        Log.info(paused ? "Tablet does not show the screen (File & Terminal or RevDesk in the background): video paused, session remained connected."
                        : "Tablet is showing the screen again. Video resumed.")
        if paused {
            stopStreaming()
        } else {
            startStreamingIfReady()
        }
    }

    /// Turns the tablet-microphone service on or off while the host keeps running.
    public func setMicEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        micEnabled = enabled
        micPlayerFailed = false
        refreshMicRequest()
    }

    /// Call after the driver was installed: a waiting tablet can start sending.
    public func micDriverChanged() {
        dispatchPrecondition(condition: .onQueue(.main))
        micPlayerFailed = false
        refreshMicRequest()
    }

    /// Turns the tablet-camera service on or off while the host keeps running.
    public func setCameraEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        cameraEnabled = enabled
        refreshCameraRequest()
    }

    public func setCameraFacing(_ facing: CameraFacing) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard facing != cameraFacing else { return }
        cameraFacing = facing
        if cameraEnabled { refreshCameraRequest() }
    }

    private func refreshCameraRequest() {
        resetCameraPipeline()
        guard let client, client.request.hello.capabilitiesExt.contains(.camera) else { return }
        server.sendCameraRequest(CameraRequestPayload(enabled: cameraEnabled, facing: cameraFacing),
                                 sessionId: client.sessionId)
        if !cameraEnabled {
            status.tabletCamera = CameraStatusPayload(state: .off, facing: cameraFacing)
            emitStatus()
        }
    }

    private func resetCameraPipeline() {
        cameraQueue.async {
            self.cameraFeed.reset()
            guard let virtualCamera = self.virtualCamera else { return }
            virtualCamera.stop()
            let state = virtualCamera.refresh(force: true)
            DispatchQueue.main.async { self.virtualCameraChanged(state) }
        }
    }

    private func virtualCameraChanged(_ state: VirtualCameraSink.State) {
        guard status.virtualCamera != state else { return }
        status.virtualCamera = state
        switch state {
        case .sending: Log.info("The tablet camera was sent to \"\(VirtualCameraSink.deviceName)\": select that camera on the application.")
        case .unavailable: Log.info("\(VirtualCameraSink.deviceName) is not installed.")
        case .ready: break
        }
        emitStatus()
    }

    private func cameraStatusChanged(_ camera: CameraStatusPayload, sessionId: UInt64) {
        guard client?.sessionId == sessionId else { return }
        let rotation = camera.rotationDegrees
        cameraQueue.async { self.cameraRotation = rotation }
        if camera.state != .active { resetCameraPipeline() }
        let was = status.tabletCamera?.state
        status.tabletCamera = camera
        if camera.state != was {
            switch camera.state {
            case .active: Log.info("Tablet camera active: \(camera.width) × \(camera.height).")
            case .denied: Log.warn("Tablet camera: camera permission denied on tablet.")
            case .unavailable: Log.warn("Tablet camera: Tablets can't open the camera.")
            case .off: break
            }
        }
        emitStatus()
    }

    private func refreshMicRequest() {
        guard let client, client.request.hello.capabilities.contains(.microphone) else {
            micPlayer.stop()
            return
        }
        let want = micEnabled && MicDriver.device(uid: MicDriver.feedUID) != nil
        server.sendMicRequest(want, sessionId: client.sessionId)
        if !want {
            micPlayer.stop()
            status.tabletMic = .off
            emitStatus()
        }
    }

    private func micStatusChanged(_ state: MicState, sessionId: UInt64) {
        guard client?.sessionId == sessionId else { return }
        status.tabletMic = state
        if state == .active && micEnabled {
            if let error = micPlayer.start() {
                if !micPlayerFailed { Log.error("Mic tablet: \(error)") }
                micPlayerFailed = true
            } else {
                Log.info("Tablet mic active. Audio is routed to 'RevDesk Mic'.")
            }
        } else {
            micPlayer.stop()
            switch state {
            case .denied: Log.warn("Tablet mic: microphone permission denied on the tablet.")
            case .unavailable: Log.warn("Tablet mic: could not open the microphone.")
            default: break
            }
        }
        emitStatus()
    }

    private func startUsbBridge() {
        usbBridge.onState = { [weak self] state in
            guard let self, self.status.running else { return }
            self.status.usbState = state
            if case .failed(let message) = state { Log.error(message) }
            self.emitStatus()
            if case .ready = state { self.pushHostRoutes() }
        }
        usbBridge.start(port: config.port, preferredSerial: config.usbSerial)
    }

    /// Forget a remembered tablet; its live session (if any) ends too.
    public func removePairedDevice(id: String) {
        config.pairedDevices?.remove(id: id)
        server.revoke(deviceIdHex: id)
    }

    public func shutdown(completion: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        status.running = false
        status.clientIP = nil
        status.activeDeviceId = nil
        status.activeConnection = nil
        status.tabletMic = nil
        status.tabletCamera = nil
        status.tabletClipboard = nil
        status.systemAudioActive = false
        micPlayer.stop()
        status.displayOnline = false
        status.inputState = .unavailable
        status.tunnelState = .stopped
        status.usbState = .stopped
        inputLock.release(.inputUnavailable, note: "host disabled")
        status.inputLock = .unavailable
        emitStatus()
        relayGeneration += 1
        usbBridge.stop()
        tunnel.stop()
        remoteAccess.stop()
        tabletClipboard.sessionEnded()
        server.stop()
        stopPermissionPolling()
        injector.reset()  // a finger still down must not leave the Mac's button held
        injector.setMode(.off)
        stopWatchingArrangement()
        let capture = self.capture
        stopStreaming()
        udpSender.close()
        Task {
            await capture?.stop()
            DispatchQueue.main.async {
                self.display.stop()
                completion()
            }
        }
    }

    private func ensureDisplay() {
        guard !config.testPattern, !display.isRunning else { return }
        displayOnline = false
        // Before the new display can change anything: the Mac's own resolution, to go back to.
        display.rememberOwnModes()
        do {
            let displayID = try display.start()
            Log.info("virtual display 'RevDesk SM-T285' created (displayID \(displayID)).")
        } catch {
            reportFatalError(error.localizedDescription)
            return
        }
        if config.mirrorByDefault {
            autoMirrorUntil = Date().addingTimeInterval(Self.autoMirrorWindow)
            Log.info("Automatic mirror: tablet will display Mac screen copy ( Mac resolution not changed). "
                + "Extend can still be selected through the Control Center → Screen Mirroring.")
        } else {
            Log.info("macOS will ask how to use this new screen: select Extend / Expand for additional screens, "
                + "or Share entire screen for Mac screen copy ( Mac resolution unchanged).")
        }
        waitForChoice()
    }

    /// Waits until the user has told macOS how to use the virtual display, then streams it.
    private func waitForChoice() {
        status.displayOnline = false
        status.displayDescription = autoMirrorUntil != nil
            ? "Preparing Mac screen mirror to tablet…"
            : "Select Extend or Share entire screen for 'RevDesk SM-T285' at macOS"
        emitStatus()
        display.waitUntilOnline(onReminder: {
            Log.info("Still waiting: select Extend or Share entire screen for 'RevDesk SM-T285' (Control Center → Screen Mirroring, or System Settings → Displays).")
        }, whileOffline: { [weak self] in
            self?.tryAutoMirror()
        }) { [weak self] online in
            guard let self, online else { return }
            self.displayOnline = true
            self.injector.setDisplay(self.display.displayID)
            self.watchArrangement()
            self.startStreamingIfReady()
        }
    }

    /// While a freshly made display waits for a choice, makes it a mirror of the Mac (at most once
    /// a second, only within `autoMirrorWindow` of its creation so a later choice of the user's is
    /// never overridden).
    private func tryAutoMirror() {
        guard let until = autoMirrorUntil else { return }
        let now = Date()
        guard now < until else {
            autoMirrorUntil = nil
            return Log.warn("Auto mirror not accepted macOS ; select Share screen or Extend at Control Center.")
        }
        if let last = lastAutoMirrorAttempt, now.timeIntervalSince(last) < 1 { return }
        lastAutoMirrorAttempt = now
        if display.mirrorMac() {
            autoMirrorUntil = nil
            Log.info("Automatic mirror active: tablet shows Mac screen copy.")
        }
    }

    /// macOS stopped using the virtual display, often without calling its termination handler.
    /// A fresh display makes macOS ask again how to use it; at most once a minute, otherwise
    /// RevDesk waits for the user's choice on the display it has.
    private func displayLeftUse() {
        stopWatchingArrangement()
        stopStreaming()
        displayOnline = false
        if let lastDisplayRemake, Date().timeIntervalSince(lastDisplayRemake) < Self.displayRemakeSpacing {
            Log.warn("macOS stopped using virtual displays; waiting for Extend or Share entire screen again.")
            waitForChoice()
            return
        }
        lastDisplayRemake = Date()
        Log.warn("Missing virtual display from macOS ; re-created…")
        display.stop()
        displayTerminated()
    }

    /// While the virtual display is in use, checks twice a second how macOS uses it: turns around
    /// a mirror that shrank the Mac, follows the user's switches between Extend and mirror, and
    /// moves the capture to whichever display holds the tablet's picture.
    private func watchArrangement() {
        stopWatchingArrangement()
        checkArrangement(firstLook: true)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.arrangementInterval, repeating: Self.arrangementInterval)
        timer.setEventHandler { [weak self] in self?.checkArrangement(firstLook: false) }
        timer.resume()
        arrangementWatch = timer
    }

    private func stopWatchingArrangement() {
        arrangementWatch?.cancel()
        arrangementWatch = nil
        arrangement = .offline
        arrangementSteadyChecks = 0
    }

    private func checkArrangement(firstLook: Bool) {
        guard display.isRunning else { return stopWatchingArrangement() }
        let now = display.reconcile(firstLook: firstLook)
        if firstLook || now != arrangement {
            arrangement = now
            arrangementSteadyChecks = 0
            let desc = display.describe(now)
            Log.info("Virtual display: \(desc)")
            status.displayOnline = now != .offline
            status.displayDescription = desc
            emitStatus()
            return  // capture follows only an arrangement that holds
        }
        arrangementSteadyChecks += 1
        if now == .offline {
            if arrangementSteadyChecks >= Self.arrangementOfflineChecks - 1 { displayLeftUse() }
            return
        }
        if arrangementSteadyChecks >= Self.arrangementSettledChecks { display.rememberOwnModes() }
        guard capture != nil else { return startStreamingIfReady() }  // e.g. it stopped while offline for a moment
        if let target = display.captureTarget(), target != captureDisplayID {
            Log.info("Image for current tablet from screen \(target) ; capture moved.")
            stopStreaming()
            startStreamingIfReady()
        }
    }

    private func displayTerminated() {
        stopWatchingArrangement()
        displayOnline = false
        status.displayOnline = false
        status.displayDescription = "Virtual display terminated macOS ; re-created…"
        emitStatus()
        injector.setDisplay(nil)
        stopStreaming()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.ensureDisplay() }
    }

    private func beginClientSession(request: ClientRequest, sessionId: UInt64, stream: NegotiatedStream) {
        stopStreaming()
        graceWorkItem?.cancel()
        graceWorkItem = nil
        audioRequested = false
        tabletWantsAudio = false
        audioQueue.async { self.audioEncoder.reset() }
        micPlayer.stop()
        // A lock belongs to the tablet that asked for it; a new tablet starts unlocked.
        inputLock.release(.inputUnavailable, note: "New tablet connected")
        client = ActiveClient(sessionId: sessionId, request: request, stream: stream)
        status.clientIP = request.ip
        status.activeDeviceId = request.identity.map { DevicePairing.hex($0.deviceId) }
        status.activeConnection = request.connectionKind
        status.transport = stream.transport
        status.targetFps = stream.fps
        status.bitrateKbps = stream.bitrateKbps
        status.inputState = stream.inputState
        status.localNetworkBlocked = false
        status.tabletMic = request.hello.capabilities.contains(.microphone) ? .off : nil
        status.tabletCamera = request.hello.capabilitiesExt.contains(.camera)
            ? CameraStatusPayload(state: .off, facing: cameraFacing) : nil
        status.tabletClipboard = request.hello.capabilitiesExt.contains(.clipboard)
        status.systemAudioActive = false
        emitStatus()
        refreshMicRequest()
        if cameraEnabled { refreshCameraRequest() }
        if stream.transport == .udp {
            do {
                try udpSender.open(host: request.host, port: request.hello.udpPort)
            } catch {
                Log.error("UDP to tablet failed to open: \(error.localizedDescription)")
            }
        }
        setTarget(StreamTarget(sessionId: sessionId, transport: stream.transport, audioEnabled: false))
        applyInputState(stream.inputState, sessionId: sessionId)
        videoPaused = false
        startRemoteAccess(request: request, sessionId: sessionId)
        startClipboard(request: request, sessionId: sessionId)
        pushHostRoutes(sessionId: sessionId)
        if config.matchClientResolution && !config.testPattern {
            if stream.width != activeWidth || stream.height != activeHeight {
                Log.info("Switching virtual display resolution from \(activeWidth)x\(activeHeight) to \(stream.width)x\(stream.height) to match tablet.")
                stopWatchingArrangement()
                displayOnline = false
                display.onTerminated = nil
                display.stop()
                activeWidth = stream.width
                activeHeight = stream.height
                display = VirtualDisplayManager(
                    name: "RevDesk SM-T285", width: activeWidth, height: activeHeight, refreshRate: 60, hiDPI: config.hiDPI)
                display.onTerminated = { [weak self] in self?.displayTerminated() }
                injector.setVideoSize(CGSize(width: activeWidth, height: activeHeight))
            }
            onClientResolution?(stream.width, stream.height)
        }
        ensureDisplay()
        startStreamingIfReady()
    }

    private func currentHostRoutes() -> [HostRoute] {
        var routes: [HostRoute] = []
        if case .ready = status.usbState {
            routes.append(HostRoute(kind: .usb, host: "127.0.0.1", port: config.port))
        }
        for lan in NetworkInfo.lanAddresses().prefix(2) {
            routes.append(HostRoute(kind: .lan, host: lan.address, port: config.port))
        }
        for vpn in NetworkInfo.vpnAddresses().prefix(2) {
            routes.append(HostRoute(kind: .remote, host: vpn.address, port: config.port))
        }
        if case .ready(let wssUrl) = status.tunnelState,
           wssUrl.hasPrefix("wss://"),
           let endpoint = TunnelConfig.parseTunnelUrl(wssUrl), endpoint.secure {
            routes.append(HostRoute(kind: .wss, host: endpoint.urlString, port: endpoint.port))
        }
        return routes
    }

    private func pushHostRoutes(sessionId: UInt64? = nil) {
        guard let targetSessionId = sessionId ?? client?.sessionId else { return }
        let routes = currentHostRoutes()
        guard !routes.isEmpty else { return }
        server.sendHostRoutes(routes, sessionId: targetSessionId)
    }

    private func endClientSession(sessionId: UInt64) {
        guard client?.sessionId == sessionId else { return }
        client = nil
        videoPaused = false
        remoteAccess.sessionEnded()
        remoteDeviceKnown = false
        tabletClipboard.sessionEnded()
        status.tabletClipboard = nil
        audioRequested = false
        tabletWantsAudio = false
        audioQueue.async { self.audioEncoder.reset() }
        micPlayer.stop()
        status.tabletMic = nil
        status.tabletCamera = nil
        resetCameraPipeline()
        status.systemAudioActive = false
        status.clientIP = nil
        status.activeDeviceId = nil
        status.activeConnection = nil
        status.transport = nil
        status.actualFps = 0
        status.actualKbps = 0
        status.encodeMs = 0
        status.inputState = .unavailable
        // Never leave the Mac locked with nobody able to drive it.
        inputLock.release(.inputUnavailable, note: "tablet disconnected")
        status.inputLock = .unavailable
        emitStatus()
        setTarget(nil)
        stopPermissionPolling()
        injector.reset()
        injector.setMode(.off)
        stopStreaming()
        udpSender.close()
        guard config.graceSeconds >= 0, !config.testPattern else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.client == nil else { return }
            Log.info("Tablet not back in \(self.config.graceSeconds) seconds: virtual display released.")
            self.stopWatchingArrangement()
            self.display.stop()
            self.displayOnline = false
        }
        graceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(config.graceSeconds), execute: work)
    }

    private func startStreamingIfReady() {
        guard let client, displayOnline, !videoPaused else { return }
        if config.testPattern {
            guard !patternActive else { return }
            patternActive = true
            generation += 1
            let stream = client.stream
            videoQueue.sync {
                createEncoder(stream)
                startPattern(fps: stream.fps, width: stream.width, height: stream.height)
            }
            return
        }
        guard capture == nil, let displayID = display.captureTarget() else { return }
        generation += 1
        let generation = self.generation
        let stream = client.stream

        videoQueue.sync { createEncoder(stream) }
        let audioOn = audioRequested && !config.testPattern
        let capture = ScreenCaptureService(
            displayID: displayID, width: stream.width, height: stream.height, fps: stream.fps, queue: videoQueue,
            audioQueue: audioQueue, capturesAudio: audioOn,
            onFrame: { [weak self] pixelBuffer, _ in self?.handleCaptured(pixelBuffer) },
            onAudio: { [weak self] sampleBuffer in self?.handleCapturedAudio(sampleBuffer) }
        )
        capture.onStopped = { [weak self] _ in
            DispatchQueue.main.async { self?.captureStopped(generation: generation) }
        }
        self.capture = capture
        captureDisplayID = displayID
        beginPowerAssertion()
        Task {
            do {
                try await capture.start()
                if audioOn {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.client?.sessionId == client.sessionId, self.audioRequested else { return }
                        self.server.sendAudioStatus(.active, sessionId: client.sessionId)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    Log.error(error.localizedDescription)
                    self.captureStopped(generation: generation)
                }
            }
        }
    }

    private func captureStopped(generation: Int) {
        guard generation == self.generation, capture != nil else { return }
        capture = nil
        videoQueue.async { self.lastPixelBuffer = nil }
        // A display macOS took offline cannot be captured; the arrangement watch notices once it
        // stays offline and makes a fresh one (see displayLeftUse).
        if !config.testPattern, display.isRunning, display.arrangement() == .offline { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.startStreamingIfReady() }
    }

    private func stopStreaming() {
        generation += 1
        patternActive = false
        if let capture {
            self.capture = nil
            Task { await capture.stop() }
        }
        videoQueue.async {
            self.patternTimer?.cancel()
            self.patternTimer = nil
            self.flushTimer?.cancel()
            self.flushTimer = nil
            self.flushRemaining = 0
            self.encoder?.stop()
            self.encoder = nil
            self.lastPixelBuffer = nil
        }
        endPowerAssertion()
    }

    private func setTarget(_ newTarget: StreamTarget?) {
        targetLock.lock()
        target = newTarget
        skipUntilKeyframe = false
        warnedLocalNetwork = false
        targetLock.unlock()
    }

    // MARK: - Touch input (main queue)

    /// What a tablet's touches can do this session. Called on the control queue during the handshake.
    private func inputState(for hello: HelloPayload) -> InputState {
        guard config.inputEnabled, hello.capabilities.contains(.touchInput) else { return .unavailable }
        if config.testPattern { return .dryRun }
        return InputInjector.isPermitted ? .active : .needsPermission
    }

    private func applyInputState(_ state: InputState, sessionId: UInt64) {
        stopPermissionPolling()
        status.inputState = state
        emitStatus()
        updateInputLockAvailability(sessionId: sessionId)
        switch state {
        case .active:
            injector.setMode(.post)
            Log.info("Touch control enabled. Tap to click, hold to right-click, and swipe with two fingers to scroll. Swipe with three fingers for Mission Control, App Exposé or Spaces, or tap with three fingers for session controls.")
        case .dryRun:
            injector.setMode(.dryRun)
            Log.info("Touch of test mode: movement on tablet is only recorded on this log, not sent to macOS.")
        case .needsPermission:
            injector.setMode(.off)
            Log.warn("Tablet touch cannot control the Mac yet. Open System Settings → Privacy & Security → Accessibility "
                + "and allow the app running revdesk-host (such as Terminal). Touch control will start automatically.")
            if !permissionRequested {
                permissionRequested = true
                InputInjector.requestPermission()
            }
            startPermissionPolling(sessionId: sessionId)
        case .unavailable:
            injector.setMode(.off)
        }
    }

    /// macOS grants Accessibility while the host runs; pick it up without a reconnect.
    private func startPermissionPolling(sessionId: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, var client = self.client, client.sessionId == sessionId, InputInjector.isPermitted else { return }
            client.stream.inputState = .active
            self.client = client
            self.server.sendInputStatus(.active, sessionId: sessionId)
            self.applyInputState(.active, sessionId: sessionId)
        }
        timer.resume()
        permissionTimer = timer
    }

    private func stopPermissionPolling() {
        permissionTimer?.cancel()
        permissionTimer = nil
    }

    // MARK: - Local input lock (main queue)

    /// Unlocks the Mac's keyboard and trackpad from the menu bar popover.
    public func unlockLocalInput() {
        dispatchPrecondition(condition: .onQueue(.main))
        inputLock.release(.menuBar)
    }

    /// A lock is offered only while the tablet's touches reach macOS (or are simulated in
    /// --test-pattern): otherwise locking would leave nobody in control of the Mac.
    private func updateInputLockAvailability(sessionId: UInt64) {
        guard let client, client.sessionId == sessionId, client.request.hello.capabilities.contains(.inputLock) else { return }
        if client.stream.inputState.acceptsInput {
            if !inputLock.state.isLocked {
                status.inputLock = .unlocked
                emitStatus()
                server.sendInputLockStatus(.unlocked, reason: .none, sessionId: sessionId)
            }
        } else {
            inputLock.release(.inputUnavailable)
            status.inputLock = .unavailable
            emitStatus()
            server.sendInputLockStatus(.unavailable, reason: .inputUnavailable, sessionId: sessionId)
        }
    }

    private func setInputLock(_ locked: Bool, sessionId: UInt64) {
        guard let client, client.sessionId == sessionId else { return }
        guard locked else {
            if inputLock.state.isLocked {
                inputLock.release(.tablet)  // reports the change through onChange
            } else {
                // Idempotent: confirm the state even when it was already unlocked.
                server.sendInputLockStatus(status.inputLock, reason: .tablet, sessionId: sessionId)
            }
            return
        }
        let inputState = client.stream.inputState
        guard inputState.acceptsInput else {
            Log.warn("The tablet requested to lock the Mac before touch control was active. The request was denied.")
            server.sendInputLockStatus(.unavailable, reason: .inputUnavailable, sessionId: sessionId)
            return
        }
        if inputLock.state.isLocked {
            server.sendInputLockStatus(inputLock.state, reason: .tablet, sessionId: sessionId)
            return
        }
        if !inputLock.engage(simulated: inputState == .dryRun) {
            server.sendInputLockStatus(.unlocked, reason: .tapFailed, sessionId: sessionId)
        }
    }

    private func inputLockChanged(_ state: InputLockState, reason: InputLockReason) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let client else { return }  // the session-end paths set status themselves
        status.inputLock = state
        emitStatus()
        if client.request.hello.capabilities.contains(.inputLock) {
            server.sendInputLockStatus(state, reason: reason, sessionId: client.sessionId)
        }
    }

    // MARK: - Power

    /// While the tablet shows the Mac, keep the displays awake even if the Mac itself sits idle.
    private func beginPowerAssertion() {
        guard powerAssertion == 0 else { return }
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "RevDesk : tablet showing Mac screen" as CFString, &powerAssertion)
    }

    private func endPowerAssertion() {
        guard powerAssertion != 0 else { return }
        IOPMAssertionRelease(powerAssertion)
        powerAssertion = 0
    }

    // MARK: - Video (videoQueue)

    private func createEncoder(_ stream: NegotiatedStream) {
        encoder?.stop()
        streamFps = stream.fps
        let encoder = VideoEncoder(
            width: stream.width,
            height: stream.height,
            fps: stream.fps,
            bitrateKbps: stream.bitrateKbps,
            sharpQuality: config.sharpQuality
        ) {
            [weak self] frame in self?.handleEncoded(frame)
        }
        encoder.onParameterSets = { [weak self] sps, pps in self?.server.sendVideoConfig(sps: sps, pps: pps) }
        do {
            try encoder.start()
            self.encoder = encoder
        } catch {
            Log.error(error.localizedDescription)
            self.encoder = nil
        }
        lastPixelBuffer = nil
        refinementsSent = Self.maxRefinements
        keyframePending = false
        encodeDeferred = false
        keyframeThrottle.reset()
    }

    /// Feeds pre-rendered synthetic frames at the stream's rate, as if they had been captured.
    private func startPattern(fps: Int, width: Int, height: Int) {
        patternTimer?.cancel()
        if patternPool.isEmpty { patternPool = TestPattern.makePool(width: width, height: height, count: 120) }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: videoQueue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / max(fps, 1)), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, !self.patternPool.isEmpty else { return }
            self.patternIndex = (self.patternIndex + 1) % self.patternPool.count
            self.handleCaptured(self.patternPool[self.patternIndex])
        }
        timer.resume()
        patternTimer = timer
    }

    private func handleCaptured(_ pixelBuffer: CVPixelBuffer) {
        lastPixelBuffer = pixelBuffer
        lastCaptureNs = Self.now()
        refinementsSent = 0
        encode(pixelBuffer)
        scheduleFlush(repeats: Self.flushRepeats)
    }

    /// Arms the repeat that pushes the newest frame out of the tablet's decoder if nothing newer is
    /// encoded first. Every capture re-arms it, so during motion it never fires.
    private func scheduleFlush(repeats: Int) {
        flushRemaining = repeats
        let timer: DispatchSourceTimer
        if let existing = flushTimer {
            timer = existing
        } else {
            timer = DispatchSource.makeTimerSource(flags: .strict, queue: videoQueue)
            timer.setEventHandler { [weak self] in self?.flushTick() }
            timer.schedule(deadline: .distantFuture, repeating: .never)
            timer.resume()
            flushTimer = timer
        }
        // A quarter interval of slack so a capture that is merely a little late wins the race.
        let delayNs = 1_000_000_000 / max(streamFps, 1) * 5 / 4
        timer.schedule(deadline: .now() + .nanoseconds(delayNs), repeating: .never, leeway: .milliseconds(1))
    }

    private func flushTick() {
        guard flushRemaining > 0, let pixelBuffer = lastPixelBuffer, encoder != nil else { return }
        flushRemaining -= 1
        encode(pixelBuffer)
        if flushRemaining > 0 {
            flushTimer?.schedule(
                deadline: .now() + .nanoseconds(1_000_000_000 / max(streamFps, 1)), repeating: .never,
                leeway: .milliseconds(1))
        }
    }

    private func encode(_ pixelBuffer: CVPixelBuffer) {
        guard let encoder else { return }
        guard server.videoPipeHasRoom() else {
            // Only the newest screen matters: `lastPixelBuffer` is encoded once the tablet catches up.
            if !encodeDeferred { deferredSinceStats += 1 }
            encodeDeferred = true
            return
        }
        encodeDeferred = false
        var ptsUs = Self.now() / 1_000
        if ptsUs <= lastPtsUs { ptsUs = lastPtsUs + 1 }
        lastPtsUs = ptsUs
        lastEncodeNs = Self.now()
        encoder.encode(pixelBuffer: pixelBuffer, ptsUs: ptsUs)
    }

    /// Forces an IDR (throttled). If the screen is idle, the last frame is re-encoded right away so
    /// the tablet recovers without waiting for the next on-screen change.
    private func requestKeyframe() {
        guard let encoder else { return }
        let now = Self.now()
        guard keyframeThrottle.shouldAllow(nowNs: now) else {
            keyframePending = true
            return
        }
        keyframePending = false
        encoder.forceKeyframe()
        if let pixelBuffer = lastPixelBuffer, now &- lastCaptureNs > 20_000_000 {
            encode(pixelBuffer)
            scheduleFlush(repeats: Self.flushRepeats)
        }
    }

    /// Runs on `videoQueue` after the tablet acknowledged video.
    private func resumeDeferredEncode() {
        guard encodeDeferred, let pixelBuffer = lastPixelBuffer else { return }
        encode(pixelBuffer)
        if !encodeDeferred { scheduleFlush(repeats: Self.flushRepeats) }
    }

    private func tick() {
        ticks += 1
        if keyframePending { requestKeyframe() }

        if let pixelBuffer = lastPixelBuffer, encoder != nil, refinementsSent < Self.maxRefinements {
            let now = Self.now()
            let sinceCapture = now &- lastCaptureNs
            let sinceEncode = now &- lastEncodeNs
            if sinceCapture >= Self.refinementDelayNs, sinceEncode >= Self.refinementSpacingNs {
                refinementsSent += 1
                encode(pixelBuffer)
                scheduleFlush(repeats: 1)  // or the sharpest refinement stays inside the decoder
            }
        }

        if ticks % Self.statsEveryTicks == 0, let encoder {
            let e = encoder.takeStats()
            let u = udpSender.takeStats()
            guard e.frames > 0 || u.abortedFrames > 0 else { return }
            let seconds = Double(Self.statsEveryTicks) * 0.05
            let fps = Int((Double(e.frames) / seconds).rounded())
            let kbps = Int((Double(e.bytes) * 8 / seconds / 1_000).rounded())
            let encodeMs = e.frames > 0 ? Double(e.encodeLatencyUsTotal) / Double(e.frames) / 1_000 : 0
            let deferred = deferredSinceStats, idrRequests = idrRequestsSinceStats
            deferredSinceStats = 0
            idrRequestsSinceStats = 0
            Log.info(String(
                format: "Stream: %.0f fps, %.0f kbps, %d keyframe (requested by tablet %d, encoder drops %d), encode %.1f ms, "
                    + "frame failed to send %d, waiting for tablet %d",
                Double(e.frames) / seconds, Double(e.bytes) * 8 / seconds / 1_000, e.keyframes, idrRequests, e.dropped,
                encodeMs, u.abortedFrames, deferred))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.client != nil else { return }
                self.status.actualFps = fps
                self.status.actualKbps = kbps
                self.status.encodeMs = encodeMs
                self.status.abortedFrames = u.abortedFrames
                self.emitStatus()
            }
        }
    }

    /// Runs on VideoToolbox's output thread.
    private func handleEncoded(_ frame: EncodedFrame) {
        targetLock.lock()
        guard let target, !(skipUntilKeyframe && !frame.isKeyframe) else {
            targetLock.unlock()
            return
        }
        skipUntilKeyframe = false
        let frameSeq = nextFrameSeq
        nextFrameSeq &+= 1
        targetLock.unlock()

        let delivered: Bool
        switch target.transport {
        case .udp:
            delivered = udpSender.send(
                frame: frame.data, sessionId: target.sessionId, frameSeq: frameSeq, ptsUs: frame.ptsUs, isKeyframe: frame.isKeyframe)
        case .tcp:
            delivered = server.sendTcpVideoFrame(
                sessionId: target.sessionId, frameSeq: frameSeq, ptsUs: frame.ptsUs, isKeyframe: frame.isKeyframe, data: frame.data)
        }
        // A missing frame breaks the reference chain: the next frame must be an IDR.
        if !delivered {
            targetLock.lock()
            skipUntilKeyframe = true
            let warn = target.transport == .udp && !warnedLocalNetwork && udpSender.isBlockedByLocalNetworkPrivacy
            if warn { warnedLocalNetwork = true }
            targetLock.unlock()
            if warn {
                Log.warn("macOS blocking UDP video to tablet (\"No route to host\"): application running revdesk-host "
                    + "does not have Local Network permission. Open System Settings → Privacy & Security → Local Network, activate "
                    + "for RevDesk or Terminal, then restart it, while the tablet automatically moves to TCP.")
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.status.localNetworkBlocked = true
                    self.emitStatus()
                }
            }
            videoQueue.async { self.keyframePending = true }
        }
    }

    /// Runs on `audioQueue`.
    private func handleCapturedAudio(_ sampleBuffer: CMSampleBuffer) {
        targetLock.lock()
        let activeTarget = target
        targetLock.unlock()
        guard let activeTarget, activeTarget.audioEnabled else { return }
        audioEncoder.process(sampleBuffer) { frame in
            switch activeTarget.transport {
            case .udp:
                let datagram = ImaAdpcmCodec.wrapUdp(frame: frame, sessionId: activeTarget.sessionId)
                udpSender.sendAudio(datagram: datagram)
            case .tcp:
                server.sendTcpAudioFrame(sessionId: activeTarget.sessionId, frame: frame)
            }
        }
    }

    private func updateAudioEnabled(_ enabled: Bool, sessionId: UInt64) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard var activeClient = client, activeClient.sessionId == sessionId else { return }
        tabletWantsAudio = enabled
        targetLock.lock()
        let allowed = systemAudioAllowed
        targetLock.unlock()
        guard !config.testPattern, activeClient.request.hello.capabilities.contains(.audio), allowed || !enabled else {
            server.sendAudioStatus(.unavailable, sessionId: sessionId)
            return
        }
        audioRequested = enabled
        status.systemAudioActive = enabled
        emitStatus()
        audioQueue.async { self.audioEncoder.reset() }
        setTarget(StreamTarget(sessionId: sessionId, transport: activeClient.stream.transport, audioEnabled: enabled))
        activeClient.stream.audioState = enabled ? .active : .off
        client = activeClient
        guard let capture else {
            // Capture not started yet (e.g. display coming online); startStreamingIfReady will apply it and emit .active.
            if !enabled { server.sendAudioStatus(allowed ? .off : .unavailable, sessionId: sessionId) }
            return
        }
        Task {
            do {
                try await capture.setAudioEnabled(enabled)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.client?.sessionId == sessionId else { return }
                    self.targetLock.lock()
                    let allowed = self.systemAudioAllowed
                    self.targetLock.unlock()
                    self.server.sendAudioStatus(self.audioRequested ? .active : (allowed ? .off : .unavailable), sessionId: sessionId)
                }
            } catch {
                Log.warn("Could not \(enabled ? "enable" : "disable") audio: \(error.localizedDescription)")
                DispatchQueue.main.async { [weak self] in
                    guard let self, var current = self.client, current.sessionId == sessionId else { return }
                    self.audioRequested = false
                    self.status.systemAudioActive = false
                    self.emitStatus()
                    self.audioQueue.async { self.audioEncoder.reset() }
                    self.setTarget(StreamTarget(sessionId: sessionId, transport: current.stream.transport, audioEnabled: false))
                    current.stream.audioState = .unavailable
                    self.client = current
                    self.server.sendAudioStatus(.unavailable, sessionId: sessionId)
                }
            }
        }
    }

    /// Tells the relay Worker about the new Quick Tunnel; the tablet is shown the relay's fixed
    /// address once it answers. Falls back to the raw URL during a long outage and keeps retrying.
    private func registerWithRelay(_ relay: TunnelRelayConfig, quickTunnelUrl: String, attempt: Int, generation: Int) {
        guard relayGeneration == generation, status.running,
              let request = relay.registerRequest(quickTunnelUrl: quickTunnelUrl) else { return }
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                guard let self, self.relayGeneration == generation, self.status.running else { return }
                if status == 200 {
                    Log.info("Relay remains active: \(relay.url) -> New Quick Tunnel registered.")
                    self.status.tunnelState = .ready(url: relay.url)
                    self.emitStatus()
                    self.pushHostRoutes()
                    return
                }
                let reason = error?.localizedDescription ?? "HTTP \(status)\(status == 401 ? " (invalid relay token, rerun cloudflare-relay/deploy.sh)" : "")"
                let retry = status == 0 || status == 408 || status == 429 || (500...599).contains(status)
                if attempt < 4 && retry {
                    Log.warn("Relay is unreachable (\(reason)), retrying…")
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(attempt * 2)) { [weak self] in
                        self?.registerWithRelay(relay, quickTunnelUrl: quickTunnelUrl, attempt: attempt + 1, generation: generation)
                    }
                    return
                }
                if self.status.tunnelState != .ready(url: quickTunnelUrl) {
                    Log.error("Relay failed (\(reason)). Use this Quick Tunnel URL temporarily: \(quickTunnelUrl)")
                    self.status.tunnelState = .ready(url: quickTunnelUrl)
                    self.emitStatus()
                    self.pushHostRoutes()
                }
                if retry {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                        self?.registerWithRelay(relay, quickTunnelUrl: quickTunnelUrl, attempt: 4, generation: generation)
                    }
                }
            }
        }.resume()
    }

    private func reportFatalError(_ message: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        Log.error(message)
        if let onFatalError {
            onFatalError(message)
        } else {
            exit(1)
        }
    }

    private func emitStatus() {
        dispatchPrecondition(condition: .onQueue(.main))
        onStatus?(status)
    }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    // MARK: - ControlServerDelegate (control queue)

    func controlServer(_ server: ControlServer, negotiate request: ClientRequest) -> NegotiatedStream {
        let hello = request.hello
        let fps = ProtocolConstants.validFps.contains(Int(hello.fps)) ? Int(hello.fps) : config.defaultFps
        let bitrate = ProtocolConstants.bitrateRangeKbps.contains(Int(hello.bitrateKbps)) ? Int(hello.bitrateKbps) : config.defaultBitrateKbps
        let transport: TransportMode = (!request.viaTunnel && hello.transport == .udp && hello.udpPort != 0) ? .udp : .tcp
        targetLock.lock()
        let audioAllowed = systemAudioAllowed
        targetLock.unlock()
        let audioState: AudioState = (!config.testPattern && audioAllowed && hello.capabilities.contains(.audio)) ? .off : .unavailable
        let targetSize: (width: Int, height: Int)
        if config.matchClientResolution && !config.testPattern {
            targetSize = DisplayPreset.resolveClientSize(
                width: Int(hello.width), height: Int(hello.height), fallback: (config.width, config.height))
        } else {
            targetSize = (config.width, config.height)
        }
        return NegotiatedStream(
            width: targetSize.width, height: targetSize.height, fps: fps, bitrateKbps: bitrate, transport: transport,
            inputState: inputState(for: hello), audioState: audioState)
    }

    func controlServer(_ server: ControlServer, didAuthenticate request: ClientRequest, sessionId: UInt64, stream: NegotiatedStream) {
        DispatchQueue.main.async { self.beginClientSession(request: request, sessionId: sessionId, stream: stream) }
    }

    func controlServer(_ server: ControlServer, didRequestKeyframeFor sessionId: UInt64) {
        videoQueue.async {
            self.idrRequestsSinceStats += 1
            self.requestKeyframe()
        }
    }

    func controlServer(_ server: ControlServer, videoPipeDrainedFor sessionId: UInt64) {
        videoQueue.async { self.resumeDeferredEncode() }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didRequestFps fps: Int, bitrateKbps: Int) {
        DispatchQueue.main.async {
            guard var client = self.client, client.sessionId == sessionId else { return }
            let fpsChanged = client.stream.fps != fps
            client.stream.fps = fps
            client.stream.bitrateKbps = bitrateKbps
            self.client = client
            self.videoQueue.async {
                self.encoder?.update(fps: fps, bitrateKbps: bitrateKbps)
                self.streamFps = fps
                if fpsChanged, self.patternTimer != nil {
                    self.startPattern(fps: fps, width: client.stream.width, height: client.stream.height)
                }
            }
            if fpsChanged, let capture = self.capture {
                Task { try? await capture.updateFps(fps) }
            }
        }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceivePointer pointer: InputPointerPayload) {
        injector.handle(pointer)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveScroll scroll: InputScrollPayload) {
        injector.handle(scroll)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveSwipe swipe: InputSwipePayload) {
        injector.handle(swipe)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveSwipeTrack track: InputSwipeTrackPayload) {
        injector.handle(track)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMoveRel moveRel: InputMoveRelPayload) {
        injector.handle(moveRel)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveText text: InputTextPayload) {
        injector.handle(text)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveKey key: InputKeyPayload) {
        injector.handle(key)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveHardwareKey key: InputHardwareKeyPayload) {
        injector.handle(key)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMouseRel mouse: InputMouseRelPayload) {
        injector.handle(mouse)
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didSetAudioEnabled enabled: Bool) {
        DispatchQueue.main.async { self.updateAudioEnabled(enabled, sessionId: sessionId) }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didSetInputLock locked: Bool) {
        DispatchQueue.main.async { self.setInputLock(locked, sessionId: sessionId) }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMicFrame frame: Data) {
        do {
            try micPlayer.enqueue(frame: frame)
        } catch {
            Log.warn("Invalid tablet microphone frame: \(error)")
        }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveMicStatus state: MicState) {
        DispatchQueue.main.async { self.micStatusChanged(state, sessionId: sessionId) }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveCameraFrame frame: CameraFramePayload) {
        cameraQueue.async {
            guard let sample = self.cameraFeed.sampleBuffer(for: frame) else { return }
            if let virtualCamera = self.virtualCamera {
                let before = virtualCamera.state
                virtualCamera.push(sample, rotationDegrees: self.cameraRotation)
                let after = virtualCamera.state
                if after != before { DispatchQueue.main.async { self.virtualCameraChanged(after) } }
            }
            DispatchQueue.main.async {
                guard self.client?.sessionId == sessionId, self.cameraEnabled else { return }
                self.onCameraSample?(sample)
            }
        }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveCameraStatus status: CameraStatusPayload) {
        DispatchQueue.main.async { self.cameraStatusChanged(status, sessionId: sessionId) }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveRemote frame: ControlFrame) {
        if frame.type == .setVideoPaused {
            let paused = frame.payload.first == 1
            DispatchQueue.main.async { self.setVideoPaused(paused, sessionId: sessionId) }
        } else {
            remoteAccess.handle(frame)
        }
    }

    func controlServer(_ server: ControlServer, sessionId: UInt64, didReceiveClipboard payload: Data) {
        DispatchQueue.main.async { self.clipboardReceived(payload, sessionId: sessionId) }
    }

    func controlServer(_ server: ControlServer, sessionDidEnd sessionId: UInt64, reason: String) {
        DispatchQueue.main.async { self.endClientSession(sessionId: sessionId) }
    }
}
