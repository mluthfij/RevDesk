import CoreMedia
import AppKit
import CoreGraphics
import Foundation
import RevDeskCore
import RevDeskHostLib

/// Owns the embedded `HostSession`, user preferences (never the PIN), permission checks,
/// and a bounded in-memory log buffer for the menu bar UI. Runs strictly on the main thread.
extension HostController.Snapshot {
    /// "RevDesk Camera" reaches other apps (the DAL plug-in is allowed to load, or the camera extension
    /// is installed), so the "Tablet Camera" window is only a preview.
    var revDeskCameraReady: Bool { dalPlugin == .ready || cameraExtension == .installed }
}

final class HostController {
    struct Snapshot: Equatable {
        var host: HostStatus
        var pin: String
        var isCustomSecret: Bool
        var port: UInt16
        var addresses: [NetworkInfo.Interface]
        var vpnAddresses: [NetworkInfo.ClassifiedAddress]
        var hasScreenRecording: Bool
        var hasAccessibility: Bool
        var awdlActive: Bool
        var inputEnabled: Bool
        var hiDPI: Bool
        var resolutionPreset: DisplayPreset
        var sharpQuality: Bool
        var mirrorByDefault: Bool
        var remoteMode: Bool
        var tunnelEnabled: Bool
        var usbEnabled: Bool
        var pairedDevices: [PairedDevice]
        var autoApproveDevices: Bool
        var autoStart: Bool
        var systemAudioEnabled: Bool
        var micEnabled: Bool
        var micDriver: MicDriver.State
        var micInstalling: Bool
        var cameraEnabled: Bool
        var remoteAccessEnabled: Bool
        var clipboardFromTabletEnabled: Bool
        var cameraFacing: CameraFacing
        var cameraExtension: CameraExtensionInstaller.State
        var dalPlugin: DalCameraPlugin.State
        var dalInstalling: Bool
        var lastError: String?
    }

    private enum DefaultsKey {
        static let port = "revdesk.port"
        static let inputEnabled = "revdesk.inputEnabled"
        static let hiDPI = "revdesk.hiDPI"
        static let resolutionPreset = "revdesk.resolutionPreset"
        static let lastTabletWidth = "revdesk.lastTabletWidth"
        static let lastTabletHeight = "revdesk.lastTabletHeight"
        static let sharpQuality = "revdesk.sharpQuality"
        static let mirrorByDefault = "revdesk.mirrorByDefault"
        static let remoteMode = "revdesk.remoteMode"
        static let tunnelEnabled = "revdesk.tunnelEnabled"
        static let usbEnabled = "revdesk.usbEnabled"
        static let autoStart = "revdesk.autoStart"
        static let systemAudio = "revdesk.systemAudioEnabled"
        static let mic = "revdesk.micEnabled"
        static let camera = "revdesk.cameraEnabled"
        static let remoteAccess = "revdesk.remoteAccessEnabled"
        static let clipboardFromTablet = "revdesk.clipboardFromTablet"
        static let cameraBack = "revdesk.cameraBack"
    }

    private static let maxLogLines = 250

    var onChange: ((Snapshot) -> Void)?
    var onLogLine: ((String) -> Void)?

    private let defaults = UserDefaults.standard
    private var session: HostSession?
    /// Remembered tablets, shared with the revdesk-host CLI.
    let pairedDevices = PairedDeviceStore(url: PairedDeviceStore.defaultURL())
    private var hostStatus = HostStatus()
    private var currentPin: String = PairingCrypto.generatePin6()
    /// Optional in-memory override set via "Custom PIN…"; never persisted to disk.
    private var customPin: String?
    private var lastError: String?
    private(set) var logLines: [String] = []
    private var pollTimer: Timer?
    private var micInstalling = false

    var port: UInt16 {
        let saved = defaults.integer(forKey: DefaultsKey.port)
        return (1_024...65_535).contains(saved) ? UInt16(saved) : ProtocolConstants.defaultPort
    }

    var inputEnabled: Bool {
        get { defaults.object(forKey: DefaultsKey.inputEnabled) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: DefaultsKey.inputEnabled)
            emit()
        }
    }

    var hiDPI: Bool {
        get { defaults.bool(forKey: DefaultsKey.hiDPI) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.hiDPI)
            emit()
        }
    }

    var resolutionPreset: DisplayPreset {
        get { defaults.string(forKey: DefaultsKey.resolutionPreset).flatMap(DisplayPreset.init(rawValue:)) ?? .auto }
        set {
            defaults.set(newValue.rawValue, forKey: DefaultsKey.resolutionPreset)
            emit()
        }
    }

    var sharpQuality: Bool {
        get { defaults.object(forKey: DefaultsKey.sharpQuality) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: DefaultsKey.sharpQuality)
            emit()
        }
    }

    /// The tablet shows a copy of the Mac as soon as it connects (default on); off asks macOS for
    /// Extend / Share entire screen as before.
    var mirrorByDefault: Bool {
        get { defaults.object(forKey: DefaultsKey.mirrorByDefault) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: DefaultsKey.mirrorByDefault)
            emit()
        }
    }

    var remoteMode: Bool {
        get { defaults.bool(forKey: DefaultsKey.remoteMode) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.remoteMode)
            emit()
        }
    }

    var tunnelEnabled: Bool {
        get { defaults.bool(forKey: DefaultsKey.tunnelEnabled) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.tunnelEnabled)
            emit()
        }
    }

    var usbEnabled: Bool {
        get { defaults.bool(forKey: DefaultsKey.usbEnabled) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.usbEnabled)
            // Live toggle: the bridge only manages adb reverse, no host restart (and no new PIN) needed.
            session?.setUsbEnabled(newValue)
            emit()
        }
    }

    /// Service: the Mac's sound on the tablet's speaker (the tablet still has its own Audio button).
    var systemAudioEnabled: Bool {
        get { defaults.object(forKey: DefaultsKey.systemAudio) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: DefaultsKey.systemAudio)
            session?.setSystemAudioEnabled(newValue)
            emit()
        }
    }

    /// Service: the tablet's microphone as the "RevDesk Mic" input on the Mac. Turning it on
    /// installs the driver first when it is missing.
    var micEnabled: Bool {
        get { defaults.bool(forKey: DefaultsKey.mic) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.mic)
            session?.setMicEnabled(newValue)
            if newValue && MicDriver.state() != .ready { installMicDriver() }
            emit()
        }
    }

    /// Service: a remembered tablet may browse the home folder and open a terminal (default off).
    var remoteAccessEnabled: Bool {
        get { defaults.bool(forKey: DefaultsKey.remoteAccess) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.remoteAccess)
            session?.setRemoteAccessEnabled(newValue)
            emit()
        }
    }

    /// Service: text copied on the tablet lands on the Mac's clipboard (default on).
    var clipboardFromTabletEnabled: Bool {
        get { defaults.object(forKey: DefaultsKey.clipboardFromTablet) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: DefaultsKey.clipboardFromTablet)
            session?.setClipboardFromTabletEnabled(newValue)
            emit()
        }
    }

    /// Service: the tablet's camera in the "Tablet Camera" window on the Mac.
    var cameraEnabled: Bool {
        get { defaults.bool(forKey: DefaultsKey.camera) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.camera)
            session?.setCameraEnabled(newValue)
            if newValue {
                cameraInstaller.activate()
                refreshDalPlugin()
                if cameraInstaller.state == .notBundled, dalPlugin == .notInstalled { installDalPlugin() }
            }
            emit()
        }
    }

    var cameraFacing: CameraFacing {
        get { defaults.bool(forKey: DefaultsKey.cameraBack) ? .back : .front }
        set {
            defaults.set(newValue == .back, forKey: DefaultsKey.cameraBack)
            session?.setCameraFacing(newValue)
            emit()
        }
    }

    /// Puts "RevDesk Camera" (the tablet camera for every Mac app) into macOS.
    let cameraInstaller = CameraExtensionInstaller()

    /// The free route to "RevDesk Camera": the DAL plug-in, for the apps that accept it (Firefox-based
    /// browsers, CapCut, Office; not Discord's calls).
    private(set) lazy var dalPlugin = DalCameraPlugin.state()
    private var dalInstalling = false

    func refreshDalPlugin() {
        dalPlugin = DalCameraPlugin.state()
        emit()
    }

    /// Installs or updates the RevDesk Camera plug-in behind macOS' administrator prompt.
    func installDalPlugin() {
        guard !dalInstalling else { return }
        dalInstalling = true
        lastError = nil
        emit()
        DispatchQueue.global(qos: .userInitiated).async {
            let error = DalCameraPlugin.install()
            DispatchQueue.main.async {
                self.dalInstalling = false
                if let error { self.lastError = error }
                self.refreshDalPlugin()
            }
        }
    }

    /// Compressed camera samples from the tablet, on the main queue.
    var onCameraSample: ((CMSampleBuffer) -> Void)?
    /// Opens the "Tablet Camera" window.
    var onShowCameraWindow: (() -> Void)?

    /// Installs or updates the RevDesk Mic driver behind macOS' administrator prompt.
    func installMicDriver() {
        guard !micInstalling else { return }
        micInstalling = true
        lastError = nil
        emit()
        DispatchQueue.global(qos: .userInitiated).async {
            let error = MicDriver.install()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.micInstalling = false
                if let error {
                    if error != "Installation cancelled." { self.lastError = error }
                    Log.warn(error)
                } else {
                    Log.info("The 'RevDesk Mic' driver is installed. Choose 'RevDesk Mic' as the microphone in your Mac apps.")
                    self.session?.micDriverChanged()
                }
                self.emit()
            }
        }
    }

    /// Opens Sound settings so the user can pick RevDesk Mic as the Mac's input.
    func openSoundInputSettings() {
        openSettings("x-apple.systempreferences:com.apple.Sound-Settings.extension?input")
    }

    var autoApproveDevices: Bool {
        get { pairedDevices.autoApprove }
        set { pairedDevices.autoApprove = newValue }
    }

    func removePairedDevice(id: String) {
        if let session {
            session.removePairedDevice(id: id)
        } else {
            pairedDevices.remove(id: id)
        }
    }

    func renamePairedDevice(id: String, to name: String) {
        pairedDevices.rename(id: id, to: name)
    }

    var autoStart: Bool {
        get { defaults.bool(forKey: DefaultsKey.autoStart) }
        set {
            defaults.set(newValue, forKey: DefaultsKey.autoStart)
            emit()
        }
    }

    var isRunning: Bool { session != nil }

    init() {
        pairedDevices.onChange = { [weak self] in
            DispatchQueue.main.async { self?.emit() }
        }
        Log.handler = { [weak self] line in
            DispatchQueue.main.async { self?.appendLog(line) }
        }
        if autoStart && CGPreflightScreenCaptureAccess() {
            start()
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            host: hostStatus,
            pin: currentPin,
            isCustomSecret: customPin != nil && currentPin == customPin,
            port: port,
            addresses: NetworkInfo.lanAddresses(),
            vpnAddresses: NetworkInfo.vpnAddresses(),
            hasScreenRecording: CGPreflightScreenCaptureAccess(),
            hasAccessibility: InputInjector.isPermitted,
            awdlActive: NetworkInfo.isAwdlActive,
            inputEnabled: inputEnabled,
            hiDPI: hiDPI,
            resolutionPreset: resolutionPreset,
            sharpQuality: sharpQuality,
            mirrorByDefault: mirrorByDefault,
            remoteMode: remoteMode,
            tunnelEnabled: tunnelEnabled,
            usbEnabled: usbEnabled,
            pairedDevices: pairedDevices.devices,
            autoApproveDevices: pairedDevices.autoApprove,
            autoStart: autoStart,
            systemAudioEnabled: systemAudioEnabled,
            micEnabled: micEnabled,
            micDriver: MicDriver.state(),
            micInstalling: micInstalling,
            cameraEnabled: cameraEnabled,
            remoteAccessEnabled: remoteAccessEnabled,
            clipboardFromTabletEnabled: clipboardFromTabletEnabled,
            cameraFacing: cameraFacing,
            cameraExtension: cameraInstaller.state,
            dalPlugin: dalPlugin,
            dalInstalling: dalInstalling,
            lastError: lastError
        )
    }

    func setPolling(_ active: Bool) {
        pollTimer?.invalidate()
        pollTimer = nil
        guard active else { return }
        // Refresh permission checkmarks and AWDL status while the popover is visible.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.emit()
        }
    }

    /// Gives the Mac its keyboard and trackpad back (the popover is reachable from the tablet).
    func unlockLocalInput() {
        session?.unlockLocalInput()
    }

    func toggle() {
        if isRunning { stop() } else { start() }
    }

    func start() {
        guard session == nil else { return }
        lastError = nil
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            lastError = "RevDesk needs Screen Recording permission. Enable it in System Settings and try again."
            openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            emit()
            return
        }

        let useTunnel = tunnelEnabled
        let envToken = ProcessInfo.processInfo.environment["CLOUDFLARED_TUNNEL_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tunnelMode: TunnelMode
        if useTunnel {
            tunnelMode = (envToken?.isEmpty == false) ? .namedToken : .quick
        } else {
            tunnelMode = .off
        }
        let pin: String
        if useTunnel {
            if let existing = customPin, TunnelConfig.isValidTunnelSecret(existing) {
                pin = existing
            } else {
                pin = TunnelConfig.generateTunnelPassphrase()
            }
        } else {
            pin = customPin ?? PairingCrypto.generatePin6()
        }
        currentPin = pin
        let preset = resolutionPreset
        let savedW = defaults.integer(forKey: DefaultsKey.lastTabletWidth)
        let savedH = defaults.integer(forKey: DefaultsKey.lastTabletHeight)
        let initialSize: (width: Int, height: Int)
        if let fixed = preset.size {
            initialSize = fixed
        } else if savedW > 0, savedH > 0 {
            initialSize = DisplayPreset.resolveClientSize(width: savedW, height: savedH)
        } else {
            initialSize = (ProtocolConstants.defaultWidth, ProtocolConstants.defaultHeight)
        }
        let effectiveRemote = remoteMode || useTunnel
        let serviceName = "RevDesk @ \(Host.current().localizedName ?? "Mac")"
        var config = HostConfiguration(
            port: port,
            width: initialSize.width,
            height: initialSize.height,
            defaultFps: effectiveRemote ? 30 : ProtocolConstants.defaultFps,
            defaultBitrateKbps: effectiveRemote ? 1_000 : ProtocolConstants.defaultBitrateKbps,
            graceSeconds: -1,
            pin: pin,
            hiDPI: hiDPI,
            serviceName: serviceName,
            testPattern: false,
            inputEnabled: inputEnabled,
            remoteMode: effectiveRemote,
            tunnelMode: tunnelMode,
            tunnelPort: useTunnel ? TunnelConfig.defaultTunnelPort(for: port) : nil,
            tunnelToken: useTunnel ? envToken : nil,
            usbEnabled: usbEnabled
        )
        config.matchClientResolution = preset == .auto
        config.sharpQuality = sharpQuality
        config.pairedDevices = pairedDevices
        config.mirrorByDefault = mirrorByDefault
        if tunnelMode == .quick { config.tunnelRelay = TunnelRelayConfig.load() }
        config.systemAudioEnabled = systemAudioEnabled
        config.micEnabled = micEnabled
        config.cameraEnabled = cameraEnabled
        config.remoteAccessEnabled = remoteAccessEnabled
        config.clipboardFromTabletEnabled = clipboardFromTabletEnabled
        config.cameraFacing = cameraFacing
        config.virtualCameraTargets = cameraInstaller.state == .notBundled
            ? [.dalPlugin] : [.cameraExtension, .dalPlugin]

        let newSession = HostSession(config: config)
        newSession.onStatus = { [weak self, weak newSession] status in
            guard let self, let newSession, self.session === newSession else { return }
            self.hostStatus = status
            self.emit()
        }
        newSession.onCameraSample = { [weak self] sample in self?.onCameraSample?(sample) }
        newSession.onClientResolution = { [weak self] width, height in
            guard let self else { return }
            self.defaults.set(width, forKey: DefaultsKey.lastTabletWidth)
            self.defaults.set(height, forKey: DefaultsKey.lastTabletHeight)
        }
        cameraInstaller.onChange = { [weak self] in self?.emit() }
        if cameraEnabled { cameraInstaller.activate() }
        newSession.onFatalError = { [weak self, weak newSession] message in
            guard let self, let newSession, self.session === newSession else { return }
            self.lastError = message
            self.stop()
        }

        session = newSession
        do {
            try newSession.start()
            Log.info("RevDesk menu bar host is running on port \(port) (touch: \(inputEnabled ? "on" : "off")).")
            emit()
        } catch {
            session = nil
            newSession.onStatus = nil
            newSession.onFatalError = nil
            lastError = "Failed to start host: \(error.localizedDescription)"
            Log.error(lastError ?? "")
            emit()
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        guard let active = session else {
            hostStatus = HostStatus()
            emit()
            completion?()
            return
        }
        session = nil
        active.onStatus = nil
        active.onFatalError = nil
        hostStatus = HostStatus()
        emit()
        active.shutdown { [weak self] in
            Log.info("Host stopped and virtual display released.")
            self?.emit()
            completion?()
        }
    }

    func regeneratePin() {
        customPin = nil
        let next = tunnelEnabled ? TunnelConfig.generateTunnelPassphrase() : PairingCrypto.generatePin6()
        currentPin = next
        if isRunning {
            stop { [weak self] in
                guard let self else { return }
                self.customPin = next
                self.start()
                self.customPin = nil
            }
        } else {
            emit()
        }
    }

    func setCustomPin(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = tunnelEnabled ? TunnelConfig.isValidTunnelSecret(trimmed) : PairingCrypto.isValidSecret(trimmed)
        guard valid else { return false }
        customPin = trimmed
        currentPin = trimmed
        if isRunning {
            stop { [weak self] in self?.start() }
        } else {
            emit()
        }
        return true
    }

    func clearCustomPin() {
        customPin = nil
        regeneratePin()
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        emit()
    }

    func requestAccessibility() {
        InputInjector.requestPermission()
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        emit()
    }

    func openLocalNetworkSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
    }

    func openDisplaysSettings() {
        openSettings("x-apple.systempreferences:com.apple.Displays-Settings.extension")
    }

    func clearLogs() {
        logLines.removeAll()
    }

    private func openSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > Self.maxLogLines {
            logLines.removeFirst(logLines.count - Self.maxLogLines)
        }
        onLogLine?(line)
    }

    private func emit() {
        onChange?(snapshot())
    }
}
