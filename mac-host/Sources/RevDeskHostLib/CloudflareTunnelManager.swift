import Foundation
import RevDeskCore

/// Manages a local `cloudflared` child process for Quick Tunnels and Named Tunnels.
/// Tokens are passed strictly via the `TUNNEL_TOKEN` environment variable, never CLI args or logs.
public final class CloudflareTunnelManager {
    public enum State: Equatable, Sendable {
        case stopped
        case starting
        case ready(url: String)
        case failed(message: String)
    }

    public var onState: ((State) -> Void)?

    private let queue = DispatchQueue(label: "revdesk.cloudflared")
    private var process: Process?
    private var pipe: Pipe?
    private var timeoutWork: DispatchWorkItem?
    private var restartWork: DispatchWorkItem?
    private var recoveryPort: UInt16?
    private var restartDelay: TimeInterval = 5
    private var outputBuffer = ""
    private var reportedReady = false
    private var stopping = false

    public init() {}

    public static func findBinary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = String(dir) + "/cloudflared"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    public func start(mode: TunnelMode, localPort: UInt16, token: String?, recoverQuickTunnel: Bool = false) {
        queue.async { [self] in
            stopLocked()
            stopping = false
            recoveryPort = (mode == .quick && recoverQuickTunnel) ? localPort : nil
            restartDelay = 5
            startLocked(mode: mode, localPort: localPort, token: token)
        }
    }

    private func startLocked(mode: TunnelMode, localPort: UInt16, token: String?) {
        reportedReady = false
        outputBuffer = ""

        switch mode {
        case .off:
            emit(.stopped)
            return
        case .manual(let url):
            if let endpoint = TunnelConfig.parseTunnelUrl(url) {
                emit(.ready(url: endpoint.urlString))
            } else {
                emit(.failed(message: "Invalid tunnel URL (use wss://...)."))
            }
            return
        case .quick, .namedToken, .namedConfig:
            break
        }

        guard let binary = Self.findBinary() else {
            emit(.failed(message: "cloudflared not installed. Run: brew install cloudflared"))
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        var env = ProcessInfo.processInfo.environment

        switch mode {
        case .quick:
            Self.reapOrphanedQuickTunnels(localPort: localPort)
            proc.arguments = ["tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(localPort)"]
        case .namedToken:
            guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
                emit(.failed(message: "CLOUDFLARED_TUNNEL_TOKEN is required for a Named Tunnel."))
                return
            }
            env["TUNNEL_TOKEN"] = token
            proc.arguments = ["tunnel", "--no-autoupdate", "run"]
        case .namedConfig(let name):
            proc.arguments = ["tunnel", "--no-autoupdate", "run", name]
        case .off, .manual:
            return
        }
        proc.environment = env

        let merged = Pipe()
        proc.standardOutput = merged
        proc.standardError = merged
        pipe = merged
        process = proc

        merged.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let chunk = String(decoding: data, as: UTF8.self)
            self?.queue.async { self?.consumeOutput(chunk, mode: mode) }
        }
        proc.terminationHandler = { [weak self] finished in
            self?.queue.async { self?.handleExit(process: finished, status: finished.terminationStatus) }
        }

        do {
            try proc.run()
            emit(.starting)
            Log.info("cloudflared (mode: \(describe(mode)), target: 127.0.0.1:\(localPort)).")
        } catch {
            process = nil
            pipe?.fileHandleForReading.readabilityHandler = nil
            pipe = nil
            failOrRecoverLocked("Failed to run cloudflared: \(error.localizedDescription)")
            return
        }

        let work = DispatchWorkItem { [weak self, weak proc] in
            guard let self, let proc, self.process === proc, !self.stopping, !self.reportedReady else { return }
            if case .quick = mode {
                self.stopProcessLocked()
                self.failOrRecoverLocked("Quick Tunnel did not connect within 30 seconds. Check the Mac’s internet connection.")
            }
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + 30, execute: work)
    }

    /// A RevDesk that was killed or crashed instead of quitting leaves its quick tunnel running,
    /// adopted by launchd: a dead URL that still holds a connection to Cloudflare. Only processes
    /// with exactly the arguments RevDesk uses and launchd as parent are stopped, never a tunnel
    /// someone runs from a terminal.
    private static func reapOrphanedQuickTunnels(localPort: UInt16) {
        let reaper = Process()
        reaper.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        reaper.arguments = ["-P", "1", "-f", "cloudflared tunnel --no-autoupdate --url http://127.0.0.1:\(localPort)$"]
        reaper.standardOutput = FileHandle.nullDevice
        reaper.standardError = FileHandle.nullDevice
        guard (try? reaper.run()) != nil else { return }
        reaper.waitUntilExit()
        if reaper.terminationStatus == 0 {
            Log.info("Stopped a Quick Tunnel left by a previous RevDesk session.")
        }
    }

    public func stop() {
        queue.sync {
            stopLocked()
            emit(.stopped)
        }
    }

    private func stopLocked() {
        stopping = true
        recoveryPort = nil
        restartWork?.cancel()
        restartWork = nil
        stopProcessLocked()
    }

    private func stopProcessLocked() {
        timeoutWork?.cancel()
        timeoutWork = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        guard let proc = process else { return }
        process = nil
        guard proc.isRunning else { return }
        proc.terminate()
        let pid = proc.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if proc.isRunning { kill(pid, SIGKILL) }
        }
    }

    private func consumeOutput(_ chunk: String, mode: TunnelMode) {
        guard !stopping else { return }
        outputBuffer.append(chunk)
        if outputBuffer.count > 16_384 {
            outputBuffer.removeFirst(outputBuffer.count - 8_192)
        }
        if !reportedReady {
            switch mode {
            case .quick:
                // Wait until the edge connection is registered before exposing/registering the URL.
                if let url = TunnelConfig.parseQuickTunnelUrl(from: outputBuffer),
                   outputBuffer.contains("Registered tunnel connection") {
                    reportedReady = true
                    restartDelay = 5
                    timeoutWork?.cancel()
                    timeoutWork = nil
                    Log.info("Cloudflare Quick Tunnel ready: \(url)")
                    emit(.ready(url: url))
                }
            case .namedToken, .namedConfig:
                if outputBuffer.contains("Registered tunnel connection") {
                    reportedReady = true
                    restartDelay = 5
                    timeoutWork?.cancel()
                    timeoutWork = nil
                    Log.info("Cloudflare Named Tunnel connected to the Cloudflare edge.")
                    emit(.ready(url: "Named Tunnel active"))
                }
            case .off, .manual:
                break
            }
        }
    }

    private func handleExit(process finished: Process, status: Int32) {
        guard !stopping, self.process === finished else { return }
        timeoutWork?.cancel()
        timeoutWork = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        self.process = nil
        failOrRecoverLocked("cloudflared stopped (code \(status)). Check the Mac’s network connection and tunnel configuration.")
    }

    private func failOrRecoverLocked(_ message: String) {
        guard let port = recoveryPort, !stopping else {
            emit(.failed(message: message))
            return
        }
        let delay = restartDelay
        restartDelay = min(delay * 2, 60)
        emit(.failed(message: "\(message) Retrying in \(Int(delay)) s."))
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopping else { return }
            self.restartWork = nil
            self.startLocked(mode: .quick, localPort: port, token: nil)
        }
        restartWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func describe(_ mode: TunnelMode) -> String {
        switch mode {
        case .quick: return "quick"
        case .namedToken: return "named-token"
        case .namedConfig(let name): return "named:\(name)"
        case .manual: return "manual"
        case .off: return "off"
        }
    }

    private func emit(_ state: State) {
        DispatchQueue.main.async { [weak self] in self?.onState?(state) }
    }
}
