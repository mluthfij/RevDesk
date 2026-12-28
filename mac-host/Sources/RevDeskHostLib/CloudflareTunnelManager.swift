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

    public func start(mode: TunnelMode, localPort: UInt16, token: String?) {
        queue.async { [self] in
            stopLocked()
            stopping = false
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
                    emit(.failed(message: "URL tunnel tidak valid (gunakan wss://...)."))
                }
                return
            case .quick, .namedToken, .namedConfig:
                break
            }

            guard let binary = Self.findBinary() else {
                emit(.failed(message: "cloudflared belum terpasang. Jalankan: brew install cloudflared"))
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
                    emit(.failed(message: "CLOUDFLARED_TUNNEL_TOKEN belum diisi untuk Named Tunnel."))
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
                self?.queue.async { self?.handleExit(status: finished.terminationStatus) }
            }

            do {
                try proc.run()
                emit(.starting)
                Log.info("cloudflared dijalankan (mode: \(describe(mode)), target: 127.0.0.1:\(localPort)).")
            } catch {
                stopLocked()
                emit(.failed(message: "Gagal menjalankan cloudflared: \(error.localizedDescription)"))
                return
            }

            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.stopping, !self.reportedReady else { return }
                if case .quick = mode {
                    self.stopLocked()
                    self.emit(.failed(message: "Quick Tunnel tidak mengembalikan URL dalam 20 detik. Cek koneksi internet Mac."))
                }
            }
            timeoutWork = work
            queue.asyncAfter(deadline: .now() + 20, execute: work)
        }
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
            Log.info("Quick Tunnel lama yang tertinggal dari RevDesk sebelumnya dihentikan.")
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
                if let url = TunnelConfig.parseQuickTunnelUrl(from: outputBuffer) {
                    reportedReady = true
                    timeoutWork?.cancel()
                    timeoutWork = nil
                    Log.info("Cloudflare Quick Tunnel siap: \(url)")
                    emit(.ready(url: url))
                }
            case .namedToken, .namedConfig:
                if outputBuffer.contains("Registered tunnel connection") {
                    reportedReady = true
                    timeoutWork?.cancel()
                    timeoutWork = nil
                    Log.info("Cloudflare Named Tunnel terhubung ke edge Cloudflare.")
                    emit(.ready(url: "Named Tunnel aktif"))
                }
            case .off, .manual:
                break
            }
        }
    }

    private func handleExit(status: Int32) {
        guard !stopping else { return }
        timeoutWork?.cancel()
        timeoutWork = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        process = nil
        emit(.failed(message: "cloudflared berhenti (kode \(status)). Pastikan konfigurasi dan jaringan Mac aktif."))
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
