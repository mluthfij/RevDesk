import Foundation
import RevDeskCore

/// Manages `adb reverse tcp:<port> tcp:<port>` for USB-cable streaming without root or drivers.
/// Keeps LAN, VPN, and WebSocket tunnel listeners completely untouched.
public final class UsbBridgeManager {
    public enum State: Equatable, Sendable {
        case stopped
        case waitingDevice
        case unauthorized
        case multipleDevices
        case ready(serial: String, model: String?)
        case failed(message: String)
    }

    public var onState: ((State) -> Void)?

    private static let pollIntervalSeconds: TimeInterval = 3.0
    private static let commandTimeoutSeconds: TimeInterval = 3.0
    private static let cleanupTimeoutSeconds: TimeInterval = 1.5

    private let queue = DispatchQueue(label: "revdesk.usb")
    private var timer: DispatchSourceTimer?
    private var binaryPath: String?
    private var activePort: UInt16 = ProtocolConstants.defaultPort
    private var preferredSerial: String?
    private var activeSerial: String?
    private var lastState: State = .stopped
    private var stopping = false

    public init() {}

    public static func findBinary() -> String? {
        var candidates: [String] = []
        if let androidHome = ProcessInfo.processInfo.environment["ANDROID_HOME"], !androidHome.isEmpty {
            candidates.append(androidHome + "/platform-tools/adb")
        }
        if let androidSdkRoot = ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"], !androidSdkRoot.isEmpty {
            candidates.append(androidSdkRoot + "/platform-tools/adb")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        candidates.append(contentsOf: [
            home + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = String(dir) + "/adb"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    public func start(port: UInt16, preferredSerial: String?) {
        queue.async { [self] in
            stopLocked()
            stopping = false
            activePort = port
            self.preferredSerial = preferredSerial

            guard let binary = Self.findBinary() else {
                emit(.failed(message: "adb tidak ditemukan (pasang Android platform-tools atau Homebrew android-platform-tools)."))
                return
            }
            binaryPath = binary
            Log.info("Kabel USB aktif: memantau adb reverse tcp:\(port) tcp:\(port) via \(binary)")
            reconcileLocked()

            let poll = DispatchSource.makeTimerSource(queue: queue)
            poll.schedule(deadline: .now() + Self.pollIntervalSeconds, repeating: Self.pollIntervalSeconds)
            poll.setEventHandler { [weak self] in self?.reconcileLocked() }
            poll.resume()
            timer = poll
        }
    }

    public func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func stopLocked() {
        stopping = true
        timer?.cancel()
        timer = nil
        if let binary = binaryPath, let serial = activeSerial {
            _ = runAdb(binary: binary, args: ["-s", serial, "reverse", "--remove", "tcp:\(activePort)"],
                       timeout: Self.cleanupTimeoutSeconds)
        }
        activeSerial = nil
        binaryPath = nil
        emit(.stopped)
    }

    private func reconcileLocked() {
        guard !stopping, let binary = binaryPath else { return }
        let listResult = runAdb(binary: binary, args: ["devices", "-l"], timeout: Self.commandTimeoutSeconds)
        guard listResult.exitCode == 0 else {
            activeSerial = nil
            emit(.failed(message: "adb devices gagal dijalankan."))
            return
        }

        let devices = UsbConfig.parseAdbDevices(listResult.output)
        switch UsbConfig.selectDevice(from: devices, preferredSerial: preferredSerial) {
        case .waiting:
            activeSerial = nil
            emit(.waitingDevice)
        case .unauthorized:
            activeSerial = nil
            emit(.unauthorized)
        case .multiple:
            activeSerial = nil
            emit(.multipleDevices)
        case .serialNotFound(let serial):
            activeSerial = nil
            emit(.failed(message: "Perangkat USB \(serial) tidak ditemukan."))
        case .selected(let device):
            ensureReverseLocked(binary: binary, device: device)
        }
    }

    private func ensureReverseLocked(binary: String, device: AdbDevice) {
        let revList = runAdb(binary: binary, args: ["-s", device.serial, "reverse", "--list"],
                             timeout: Self.commandTimeoutSeconds)
        if revList.exitCode == 0 && UsbConfig.hasReverseMapping(revList.output, port: activePort) {
            activeSerial = device.serial
            emit(.ready(serial: device.serial, model: device.model))
            return
        }
        let spec = "tcp:\(activePort)"
        let apply = runAdb(binary: binary, args: ["-s", device.serial, "reverse", spec, spec],
                           timeout: Self.commandTimeoutSeconds)
        if apply.exitCode == 0 {
            activeSerial = device.serial
            Log.info("Kabel USB siap: adb -s \(device.serial) reverse \(spec) \(spec)")
            emit(.ready(serial: device.serial, model: device.model))
        } else {
            activeSerial = nil
            let detail = apply.output.trimmingCharacters(in: .whitespacesAndNewlines)
            emit(.failed(message: detail.isEmpty ? "Gagal memasang adb reverse." : detail))
        }
    }

    private func emit(_ state: State) {
        guard state != lastState else { return }
        lastState = state
        let callback = onState
        DispatchQueue.main.async {
            callback?(state)
        }
    }

    private struct CommandResult {
        let exitCode: Int32
        let output: String
    }

    private func runAdb(binary: String, args: [String], timeout: TimeInterval) -> CommandResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        let finished = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in finished.signal() }
        do {
            try proc.run()
        } catch {
            return CommandResult(exitCode: -1, output: error.localizedDescription)
        }

        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            proc.terminate()
            _ = finished.wait(timeout: .now() + 0.5)
            return CommandResult(exitCode: -2, output: "adb timeout")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        return CommandResult(exitCode: proc.terminationStatus, output: text)
    }
}
