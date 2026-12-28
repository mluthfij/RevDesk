# Cloudflare Tunnel (`WSS :443`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Menambahkan transport WebSocket terenkripsi (`wss://` di port `443`) dan manajemen otomatis **`cloudflared`** (Quick Tunnel & Named Tunnel) agar **RevDesk** dapat menghubungkan MacBook Pro M1 Pro dan **SM-T285** (`Android 7.1.2`, API 25) melalui Wi-Fi ketat yang memblokir VPN/UDP (seperti `STARBUCKS WIFI`) tanpa aplikasi VPN di tablet.

**Architecture:** Listener WebSocket kedua di `ControlServer` mengikat strictly ke `127.0.0.1:<wsPort>` menggunakan `NWProtocolWebSocket` bawaan macOS `Network.framework` (tanpa Bonjour, TCP-only, `RemotePolicy.forMode(remote: true)`). `CloudflareTunnelManager` menjalankan `cloudflared` untuk Quick Tunnel atau Named Tunnel dan menghentikannya bersih saat host berhenti. Di Android, `WebSocketStream.java` murni Java (RFC 6455 + inline RFC 4648 Base64 + TLS hostname verification) membungkus `InputStream`/`OutputStream` sehingga `ControlClient` dan seluruh format wire `TM` dipakai ulang tanpa dependensi pihak ketiga.

**Tech Stack:** Swift 5 language mode (Apple Swift 6.4.4, `Network.framework`, `Security`, `XCTest`), Java 8 (`javac --release 8 -Xlint:all -Werror`, zero-dep JVM test harness via `android-app/test.sh`), Android SDK command-line tools (`aapt2`/`d8`/`apksigner`, `minSdk 23`, `targetSdk 35`), `cloudflared` (CLI eksternal via Homebrew).

**Spec:** [docs/superpowers/specs/2026-12-24-cloudflare-tunnel-wss-design.md](../specs/2026-12-24-cloudflare-tunnel-wss-design.md)

## Global Constraints

- Nol dependensi pihak ketiga baru di Swift (`Package.swift`) maupun Java (`android-app/build.sh` tanpa Gradle).
- Kompatibel mundur penuh dengan mode LAN (`TCP 47910` + `UDP`) dan mode ZeroTier eksisting; byte wire protokol `TM` v1 tidak berubah.
- Android `minSdk 23` dan SM-T285 `API 25`: **dilarang** memakai `java.util.Base64` (API 26+) atau API `android.*` di kelas Java murni yang dijalankan `android-app/test.sh`.
- Listener WebSocket di Mac **wajib** mengikat `127.0.0.1:<wsPort>` saja (tanpa Bonjour) dan selalu memaksa `transport = .tcp` + `RemotePolicy.forMode(remote: true)`.
- Jalur tunnel **wajib** memakai passphrase 12–128 karakter tanpa karakter kontrol (PIN 6 digit ditolak); PIN/passphrase dan `CLOUDFLARED_TUNNEL_TOKEN` **tidak pernah** ditulis ke disk, `UserDefaults`, `SharedPreferences`, argumen CLI proses anak, atau log.
- Android **menolak** `ws://` untuk alamat selain loopback (`127.0.0.1`, `::1`, `localhost`) dan **selalu** memverifikasi sertifikat + hostname pada `wss://`.
- Batas maksimum satu pesan binary WebSocket: **`2 * 1024 * 1024` byte (2 MB)** di kedua sisi; frame opcode `text` selalu ditolak.
- Commit atomik & semantik di branch `main` (tanpa push sebelum selesai diverifikasi dan dikonfirmasi user).

## Review Focus

- **Android API 25 tidak memiliki `java.util.Base64`**: encoder Base64 RFC 4648 mini harus menghasilkan padding tepat untuk panjang 0, 1, 2, 3, 16, dan 20 byte — dipin di `WebSocketStreamTest` (Task 5).
- **Keyframe H.264 melebihi 125 byte dan 65.535 byte serta dapat terfragmentasi**: encoder/decoder RFC 6455 harus menangani panjang 7-bit, 16-bit (`126`), 64-bit (`127`), fragmentasi `continuation` frame, dan control frame `Ping` yang menyelinap di tengah fragment — dipin di `WebSocketStreamTest` (Task 5).
- **Frame non-binary (`text`) atau pesan > 2 MB dari endpoint bermasalah**: harus langsung ditolak tanpa membengkakkan memori — dipin di `WebSocketStreamTest` (Task 5).
- **Variasi input URL (`WSS://`, trailing slash, port kustom, path/query, `ws://[::1]:47911`, penolakan `ws://1.2.3.4` dan `ws://example.com`)**: harus di-parse dan divalidasi identik di Swift dan Java — dipin di `TunnelConfigTests` (Task 1) dan `ProtocolAndReassemblerTest` (Task 4).
- **Log Quick Tunnel `cloudflared` dengan garis kotak `|`, kode ANSI, tanda baca di akhir URL, atau URL terpotong lintas newline**: `parseQuickTunnelUrl` hanya menangkap URL valid `trycloudflare.com` bersih dan mengonversi `https://` → `wss://` — dipin di `TunnelConfigTests` (Task 1).

---

### Task 1: `RevDeskCore/TunnelConfig.swift` (pure Swift helpers & tests)

**Files:**
- Create: `mac-host/Sources/RevDeskCore/TunnelConfig.swift`
- Test: `mac-host/Tests/RevDeskCoreTests/TunnelConfigTests.swift`

**Interfaces:**
- Consumes: `PairingCrypto.isValidPin(_:)`, `PairingCrypto.isValidSecret(_:)`, `AddressClassifier.normalizeHost(_:)`
- Produces:
  - `public enum TunnelMode: Equatable, Sendable { case off; case quick; case namedToken; case namedConfig(name: String); case manual(url: String) }`
  - `public struct TunnelEndpoint: Equatable, Sendable { public let host: String; public let port: UInt16; public let path: String; public let secure: Bool; public var urlString: String }`
  - `public enum TunnelConfig`:
    - `public static let maxWebSocketMessageBytes = 2 * 1_024 * 1_024`
    - `public static let defaultTunnelPortOffset: UInt16 = 1`
    - `public static func defaultTunnelPort(for controlPort: UInt16) -> UInt16`
    - `public static func isLoopbackHost(_ rawHost: String) -> Bool`
    - `public static func isValidTunnelSecret(_ secret: String) -> Bool`
    - `public static func generateTunnelPassphrase(length: Int = 16) -> String`
    - `public static func parseTunnelUrl(_ raw: String) -> TunnelEndpoint?`
    - `public static func parseQuickTunnelUrl(from logText: String) -> String?`

- [ ] **Step 1: Write failing test `mac-host/Tests/RevDeskCoreTests/TunnelConfigTests.swift`**

```swift
import XCTest
@testable import RevDeskCore

final class TunnelConfigTests: XCTestCase {
    func testParseTunnelUrlAcceptsWssAndLoopbackWsOnly() {
        let wss = TunnelConfig.parseTunnelUrl("  WSS://revdesk.example.com  ")
        XCTAssertEqual(wss?.host, "revdesk.example.com")
        XCTAssertEqual(wss?.port, 443)
        XCTAssertEqual(wss?.path, "/")
        XCTAssertEqual(wss?.secure, true)
        XCTAssertEqual(wss?.urlString, "wss://revdesk.example.com/")

        let custom = TunnelConfig.parseTunnelUrl("wss://sub.domain.test:8443/ws/revdesk?v=1")
        XCTAssertEqual(custom?.host, "sub.domain.test")
        XCTAssertEqual(custom?.port, 8443)
        XCTAssertEqual(custom?.path, "/ws/revdesk?v=1")
        XCTAssertEqual(custom?.secure, true)

        let v4Loop = TunnelConfig.parseTunnelUrl("ws://127.0.0.1:47911")
        XCTAssertEqual(v4Loop?.host, "127.0.0.1")
        XCTAssertEqual(v4Loop?.port, 47911)
        XCTAssertEqual(v4Loop?.secure, false)

        let v6Loop = TunnelConfig.parseTunnelUrl("ws://[::1]:47911/stream")
        XCTAssertEqual(v6Loop?.host, "::1")
        XCTAssertEqual(v6Loop?.port, 47911)
        XCTAssertEqual(v6Loop?.path, "/stream")

        XCTAssertNotNil(TunnelConfig.parseTunnelUrl("ws://localhost:47911"))

        XCTAssertNil(TunnelConfig.parseTunnelUrl("ws://example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("ws://1.2.3.4:47911"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("ws://192.168.1.7:47911"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("http://revdesk.example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("https://revdesk.example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("wss://"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("wss://user:pass@revdesk.example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("wss://revdesk.example.com:99999"))
    }

    func testParseQuickTunnelUrlHandlesBoxBordersAnsiAndTrailingPunctuation() {
        let box = """
            2026-12-24T08:30:00Z INF +------------------------------------------------------------------+
            2026-12-24T08:30:00Z INF |  https://quiet-river-42.trycloudflare.com                        |
            2026-12-24T08:30:00Z INF +------------------------------------------------------------------+
            """
        XCTAssertEqual(TunnelConfig.parseQuickTunnelUrl(from: box), "wss://quiet-river-42.trycloudflare.com")

        let ansiAndPunct = "Ready at \u{001B}[32mhttps://blue-sky.trycloudflare.com.\u{001B}[0m"
        XCTAssertEqual(TunnelConfig.parseQuickTunnelUrl(from: ansiAndPunct), "wss://blue-sky.trycloudflare.com")

        let apiDomain = "https://api.trycloudflare.com/tunnel"
        XCTAssertNil(TunnelConfig.parseQuickTunnelUrl(from: apiDomain))

        let unrelated = "https://example.com/trycloudflare.com"
        XCTAssertNil(TunnelConfig.parseQuickTunnelUrl(from: unrelated))
    }

    func testTunnelSecretRejectsSixDigitPinAndAcceptsStrongPassphrase() {
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret("123456"))
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret("short-pass"))
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret(String(repeating: "a", count: 129)))
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret("strong-pass\nline2"))
        XCTAssertTrue(TunnelConfig.isValidTunnelSecret("revdesk-cafe-2026"))
        XCTAssertTrue(TunnelConfig.isValidTunnelSecret(String(repeating: "z", count: 12)))
    }

    func testGenerateTunnelPassphraseAndDefaultPort() {
        let first = TunnelConfig.generateTunnelPassphrase()
        let second = TunnelConfig.generateTunnelPassphrase()
        XCTAssertEqual(first.count, 16)
        XCTAssertTrue(TunnelConfig.isValidTunnelSecret(first))
        XCTAssertFalse(PairingCrypto.isValidPin(first))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(TunnelConfig.defaultTunnelPort(for: 47_910), 47_911)
        XCTAssertEqual(TunnelConfig.defaultTunnelPort(for: 65_535), 65_534)
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd mac-host && swift test --filter TunnelConfigTests`
Expected: FAIL (`cannot find 'TunnelConfig' in scope`).

- [ ] **Step 3: Implement `mac-host/Sources/RevDeskCore/TunnelConfig.swift`**

```swift
import Foundation
import Security

public enum TunnelMode: Equatable, Sendable {
    case off
    case quick
    case namedToken
    case namedConfig(name: String)
    case manual(url: String)
}

public struct TunnelEndpoint: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let path: String
    public let secure: Bool

    public var urlString: String {
        let scheme = secure ? "wss" : "ws"
        let hostText = host.contains(":") ? "[\(host)]" : host
        let defaultPort: UInt16 = secure ? 443 : 80
        let portText = port == defaultPort ? "" : ":\(port)"
        return "\(scheme)://\(hostText)\(portText)\(path)"
    }
}

public enum TunnelConfig {
    public static let maxWebSocketMessageBytes = 2 * 1_024 * 1_024
    public static let defaultTunnelPortOffset: UInt16 = 1
    private static let passphraseAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")

    public static func defaultTunnelPort(for controlPort: UInt16) -> UInt16 {
        controlPort == 65_535 ? 65_534 : controlPort + defaultTunnelPortOffset
    }

    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = AddressClassifier.normalizeHost(rawHost).lowercased()
        return host == "127.0.0.1" || host == "::1" || host == "localhost"
    }

    /// Tunnel traffic crosses the public internet via Cloudflare: reject 6-digit PINs.
    public static func isValidTunnelSecret(_ secret: String) -> Bool {
        !PairingCrypto.isValidPin(secret) && PairingCrypto.isValidSecret(secret)
    }

    public static func generateTunnelPassphrase(length: Int = 16) -> String {
        precondition(length >= 12 && length <= 64)
        var bytes = [UInt8](repeating: 0, count: length)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return String(bytes.map { passphraseAlphabet[Int($0) % passphraseAlphabet.count] })
    }

    /// Accepts `wss://...` for any host and `ws://...` strictly for loopback development/tests.
    public static func parseTunnelUrl(_ raw: String) -> TunnelEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss" || scheme == "ws",
              components.user == nil, components.password == nil,
              let rawHost = components.host, !rawHost.isEmpty
        else { return nil }

        let secure = scheme == "wss"
        let host = AddressClassifier.normalizeHost(rawHost)
        guard !host.isEmpty else { return nil }
        if !secure && !isLoopbackHost(host) { return nil }

        let port: UInt16
        if let rawPort = components.port {
            guard (1...65_535).contains(rawPort) else { return nil }
            port = UInt16(rawPort)
        } else {
            port = secure ? 443 : 80
        }

        var path = components.percentEncodedPath
        if path.isEmpty { path = "/" }
        if let query = components.percentEncodedQuery, !query.isEmpty {
            path += "?\(query)"
        }
        return TunnelEndpoint(host: host, port: port, path: path, secure: secure)
    }

    /// Extracts a Quick Tunnel hostname from `cloudflared` output and returns `wss://<host>`.
    public static func parseQuickTunnelUrl(from logText: String) -> String? {
        let pattern = #"https://([a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?\.trycloudflare\.com)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(logText.startIndex..<logText.endIndex, in: logText)
        for match in regex.matches(in: logText, range: nsRange) {
            guard let hostRange = Range(match.range(at: 1), in: logText) else { continue }
            let host = String(logText[hostRange]).lowercased()
            if host == "api.trycloudflare.com" { continue }
            return "wss://\(host)"
        }
        return nil
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd mac-host && swift test --filter TunnelConfigTests`
Expected: PASS (4/4 tests).

- [ ] **Step 5: Commit**

```bash
git add mac-host/Sources/RevDeskCore/TunnelConfig.swift mac-host/Tests/RevDeskCoreTests/TunnelConfigTests.swift
git commit -m "feat(mac-core): add Cloudflare Tunnel URL, passphrase, and log parser"
```

---

### Task 2: `ControlServer` Loopback WebSocket Listener & `CloudflareTunnelManager`

**Files:**
- Modify: `mac-host/Sources/RevDeskHostLib/ControlServer.swift`
- Create: `mac-host/Sources/RevDeskHostLib/CloudflareTunnelManager.swift`

**Interfaces:**
- Consumes: `TunnelConfig`, `TunnelMode`, `RemotePolicy`
- Produces:
  - `ControlServer.init(port: UInt16, pin: String, serviceName: String, txtRecord: [String: String], remoteMode: Bool = false, tunnelPort: UInt16? = nil)`
  - `ClientRequest.viaTunnel: Bool` (default `false`)
  - `public final class CloudflareTunnelManager`:
    - `public enum State: Equatable, Sendable { case stopped; case starting; case ready(url: String); case failed(message: String) }`
    - `public var onState: ((State) -> Void)?`
    - `public static func findBinary() -> String?`
    - `public func start(mode: TunnelMode, localPort: UInt16, token: String?)`
    - `public func stop()`

- [ ] **Step 1: Update `ControlServer.swift` with loopback WS listener + binary-only transport adapter**

Key exact changes in `mac-host/Sources/RevDeskHostLib/ControlServer.swift`:
1. Add `let viaTunnel: Bool` to `ClientRequest` (default `false` in memberwise init).
2. Add `private let tunnelPort: UInt16?`, `private let tunnelPolicy = RemotePolicy.forMode(remote: true)`, `private let tunnelRateLimiter = AuthRateLimiter(...)`, and `private var wsListener: NWListener?`.
3. Add `tunnelPort: UInt16? = nil` parameter to `init(...)` and reject weak secrets when `tunnelPort != nil` via `precondition(TunnelConfig.isValidTunnelSecret(pin), ...)`.
4. In `start()`, when `let tunnelPort`, create a second `NWListener` with:
   - `let wsOptions = NWProtocolWebSocket.Options()`
   - `wsOptions.autoReplyPing = true`
   - `wsOptions.maximumMessageSize = TunnelConfig.maxWebSocketMessageBytes`
   - `wsOptions.setClientRequestHandler(queue) { [weak self] _, headers in ... }` capturing `CF-Connecting-IP` (lowercased header lookup) for logging/rate limiting into a pending variable or per-connection `metadata` check via `NWProtocolWebSocket.Metadata` — **wait:** because `setClientRequestHandler` doesn't pass the `NWConnection`, instead store the client IP safely by noting `clientIP` per `NWListener` callback queue in FIFO order ONLY for logging/rate-limiting (`var pendingCfIps: [String] = []`), falling back to `"tunnel"` if empty or mismatched! Never trust it for authentication bypass.
   - `parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)`
   - `parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwWsPort)`
   - **No `listener.service` (no Bonjour advertising!).**
   - `listener.newConnectionHandler = { [weak self] conn in self?.accept(conn, isWebSocket: true) }`
5. In `ClientConnection`: store `let isWebSocket: Bool`, helper `func policy(defaultPolicy: RemotePolicy, tunnelPolicy: RemotePolicy) -> RemotePolicy`, and helper `func rateLimiter(defaultLimiter: AuthRateLimiter, tunnelLimiter: AuthRateLimiter) -> AuthRateLimiter`.
6. Update `receive(_ client:)` to branch on `client.isWebSocket`:
   - WebSocket uses `client.connection.receiveMessage { data, context, isComplete, error in ... }`.
   - Extract `NWProtocolWebSocket.Metadata`: if `opcode == .text`, close with `"frame teks tidak didukung"`; if `opcode == .close`, close cleanly; if `opcode == .binary` and `data` non-empty, append to `client.buffer` (guard `client.buffer.count <= TunnelConfig.maxWebSocketMessageBytes`), update `lastInboundNs`, call `process(client)`.
7. Update `sendBytes(_ data: Data, to client:, completion:)` so WebSocket wraps every send in `NWConnection.ContentContext(identifier: "tm", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])`, while TCP uses `.defaultMessage`. Use this helper in `send(_ frame:)`, `fail(...)`, `sendTcpAudioFrame(...)`, and `sendTcpVideoFrame(...)`.
8. In `handle(.hello)` and `handle(.authProof)`: pass `client.viaTunnel = client.isWebSocket` in `ClientRequest`, and use `tunnelPolicy` / `tunnelRateLimiter` for WebSocket clients.
9. In `checkTimeouts()`: check each client against its own `staleAfterNs` / `handshakeTimeoutNs` (`tunnelPolicy` for WS clients, `policy` for TCP clients).
10. In `stop()`: cancel `wsListener` alongside `listener`.

- [ ] **Step 2: Create `mac-host/Sources/RevDeskHostLib/CloudflareTunnelManager.swift`**

```swift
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
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                self?.queue.async { self?.consumeOutput(chunk, mode: mode) }
            }
            proc.terminationHandler = { [weak self] finished in
                self?.queue.async { self?.handleExit(status: finished.terminationStatus, mode: mode) }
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

    private func handleExit(status: Int32, mode: TunnelMode) {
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
```

- [ ] **Step 3: Build & run Swift tests**

Run: `cd mac-host && swift test && swift build`
Expected: PASS (all existing + Task 1 tests, zero errors).

- [ ] **Step 4: Commit**

```bash
git add mac-host/Sources/RevDeskHostLib/ControlServer.swift mac-host/Sources/RevDeskHostLib/CloudflareTunnelManager.swift
git commit -m "feat(mac-host): add loopback WebSocket listener and CloudflareTunnelManager"
```

---

### Task 3: Wire `HostSession`, CLI (`revdesk-host`), and Menu Bar (`RevDesk.app`)

**Files:**
- Modify: `mac-host/Sources/RevDeskHostLib/HostSession.swift`
- Modify: `mac-host/Sources/RevDeskHost/main.swift`
- Modify: `mac-host/Sources/RevDeskApp/HostController.swift`
- Modify: `mac-host/Sources/RevDeskApp/PopoverViewController.swift`

**Interfaces:**
- Consumes: `TunnelMode`, `TunnelConfig`, `CloudflareTunnelManager`, `ControlServer(..., tunnelPort:)`
- Produces:
  - `HostConfiguration.tunnelMode: TunnelMode`, `tunnelPort: UInt16`, `tunnelToken: String?`
  - `HostStatus.tunnelState: CloudflareTunnelManager.State`
  - CLI flags: `--tunnel`, `--tunnel-name NAMA`, `--tunnel-token-env`, `--tunnel-port N`, `--tunnel-url wss://...`
  - `RevDesk.app`: toggle `Cloudflare Tunnel (WSS :443)`, baris `WSS` + tombol `Salin URL`

- [ ] **Step 1: Update `HostSession.swift`**

1. Add `public var tunnelMode: TunnelMode = .off`, `public var tunnelPort: UInt16? = nil`, `public var tunnelToken: String? = nil` to `HostConfiguration` + its `init`.
2. Add `public var tunnelState: CloudflareTunnelManager.State = .stopped` to `HostStatus`.
3. Hold `private let tunnel = CloudflareTunnelManager()`.
4. In `init`: pass `tunnelPort: config.tunnelMode == .off ? nil : (config.tunnelPort ?? TunnelConfig.defaultTunnelPort(for: config.port))` to `ControlServer(...)` and set `remoteMode: config.remoteMode || config.tunnelMode != .off`.
5. In `controlServer(_:negotiate:)`: force `let transport: TransportMode = (!request.viaTunnel && hello.transport == .udp && hello.udpPort != 0) ? .udp : .tcp`.
6. In `start()`: wire `tunnel.onState` to update `status.tunnelState` + `emitStatus()`, and call `tunnel.start(mode: config.tunnelMode, localPort: wsPort, token: config.tunnelToken)` when `config.tunnelMode != .off`.
7. In `shutdown(completion:)`: call `tunnel.stop()`.

- [ ] **Step 2: Update `RevDeskHost/main.swift` CLI flags**

1. Add `tunnelMode: TunnelMode = .off`, `tunnelPort: UInt16?`, `tunnelUrl: String?` to `CLIOptions` and `usage`.
2. Parse `--tunnel` (Quick Tunnel), `--tunnel-name NAMA`, `--tunnel-token-env` (reads `CLOUDFLARED_TUNNEL_TOKEN`), `--tunnel-port N` (`1024...65535`), `--tunnel-url URL` (validates via `TunnelConfig.parseTunnelUrl`). Reject combining multiple tunnel modes.
3. When `options.tunnelMode != .off`:
   - Force `options.remoteMode = true` (default `30 fps`, `1000 kbps`).
   - Reject `--pin` (6-digit PIN) with clear error: `"--pin 6 digit tidak boleh dipakai bersama tunnel; gunakan --secret / REVDESK_SECRET >= 12 karakter atau biarkan dibuat otomatis."`
   - If no `--secret` / `REVDESK_SECRET`, generate `TunnelConfig.generateTunnelPassphrase()` and print it in the startup banner (never log to file).
   - Print tunnel mode / local WS port (`127.0.0.1:<wsPort>`).

- [ ] **Step 3: Update `HostController.swift` & `PopoverViewController.swift`**

1. Add `tunnelEnabled: Bool` (`DefaultsKey.tunnelEnabled = "revdesk.tunnelEnabled"`). Never store `CLOUDFLARED_TUNNEL_TOKEN` or passphrase in `UserDefaults`.
2. In `HostController.start()`:
   - If `tunnelEnabled`:
     - Ensure `pin` passes `TunnelConfig.isValidTunnelSecret(pin)`, else auto-generate `TunnelConfig.generateTunnelPassphrase()`.
     - Determine `tunnelMode`: `.namedToken` if env `CLOUDFLARED_TUNNEL_TOKEN` is non-empty, else `.quick`.
     - Pass `tunnelMode`, `tunnelToken: envToken`, `remoteMode: true`, `defaultFps: 30`, `defaultBitrateKbps: 1_000`.
3. In `PopoverViewController.swift`:
   - Add `tunnelSwitch` row `"Cloudflare Tunnel (WSS :443)"` (enabled only when `!running`).
   - Add `wssRow` inside `connectionCard` showing `"Memulai tunnel…"` / `"wss://….trycloudflare.com"` / error text + `copyWssButton`.
   - When `pin` is a passphrase (not 6-digit), still allow `copyPinButton` to copy it and display `"Passphrase aktif"` (or masked hint).

- [ ] **Step 4: Build CLI, rebuild `RevDesk.app`, and run CLI flag smoke tests**

Run:
```bash
cd mac-host && swift test && swift build -c release && bash build-app.sh
.build/release/revdesk-host --tunnel --pin 123456 2>&1 || true
.build/release/revdesk-host --tunnel --tunnel-name foo 2>&1 || true
```
Expected: Both invalid flag combinations exit non-zero (code 64) with clear Indonesian error messages; `RevDesk.app` builds and signs cleanly.

- [ ] **Step 5: Commit**

```bash
git add mac-host/Sources/RevDeskHostLib/HostSession.swift mac-host/Sources/RevDeskHost/main.swift mac-host/Sources/RevDeskApp/HostController.swift mac-host/Sources/RevDeskApp/PopoverViewController.swift
git commit -m "feat(mac-host): wire Cloudflare Tunnel WSS into session, CLI, and menu bar app"
```

---

### Task 4: Android `Protocol.java` Endpoint Parser & `SavedHostsStore.java` WSS Support

**Files:**
- Modify: `android-app/src/main/java/com/revdesk/client/Protocol.java`
- Modify: `android-app/src/main/java/com/revdesk/client/SavedHostsStore.java`
- Test: `android-app/src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java`
- Test: `android-app/src/test/java/com/revdesk/client/SavedHostsTest.java`

**Interfaces:**
- Produces:
  - `Protocol.MAX_WS_MESSAGE_BYTES = 2 * 1_024 * 1_024`
  - `Protocol.Endpoint` (`public final String host; public final int port; public final String path; public final boolean useWebSocket; public final boolean secure; public String displayHost()`)
  - `Protocol.isLoopbackHost(String rawHost)`
  - `Protocol.isValidTunnelSecret(String secret)`
  - `Protocol.parseEndpoint(String raw, int defaultPort)` (returns `null` if invalid or non-loopback `ws://`)

- [ ] **Step 1: Add failing tests to `ProtocolAndReassemblerTest.java` and `SavedHostsTest.java`**

Add assertions covering:
- `Protocol.parseEndpoint("192.168.1.7", 47910)` → `useWebSocket = false`, `port = 47910`.
- `Protocol.parseEndpoint("[fd00::1]", 47910)` → `host = "fd00::1"`, `useWebSocket = false`.
- `Protocol.parseEndpoint("WSS://revdesk.example.com", 47910)` → `useWebSocket = true`, `secure = true`, `port = 443`, `path = "/"`.
- `Protocol.parseEndpoint("wss://sub.test:8443/ws?a=1", 47910)` → `port = 8443`, `path = "/ws?a=1"`.
- `Protocol.parseEndpoint("ws://127.0.0.1:47911", 47910)` → `useWebSocket = true`, `secure = false`, `port = 47911`.
- `Protocol.parseEndpoint("ws://[::1]:47911/x", 47910)` → `host = "::1"`, `port = 47911`, `path = "/x"`.
- `Protocol.parseEndpoint("ws://example.com", 47910)` → `null`.
- `Protocol.parseEndpoint("ws://1.2.3.4:47911", 47910)` → `null`.
- `Protocol.parseEndpoint("http://revdesk.example.com", 47910)` → `null`.
- `Protocol.isValidTunnelSecret("123456")` → `false`; `"revdesk-cafe-2026"` → `true`.
- `SavedHostsStore` round-trips `new SavedHostsStore.Entry("Starbucks", "wss://revdesk.example.com", 443, true)` cleanly without mangling `:` or `/`.

- [ ] **Step 2: Run tests to verify failure**

Run: `bash android-app/test.sh`
Expected: FAIL (`cannot find symbol: method parseEndpoint`).

- [ ] **Step 3: Implement `Endpoint`, `parseEndpoint`, `isLoopbackHost`, `isValidTunnelSecret` in `Protocol.java` and preserve `wss://` in `SavedHostsStore.java`**

In `Protocol.java`, parse `wss://` / `ws://` cleanly without `java.net.URI` quirks (reject userinfo `@`, reject non-loopback `ws://`, accept `[::1]` IPv6 literals, default port `443` for `wss://` and `80` for `ws://`, ensure path starts with `/`). In `SavedHostsStore.Entry.displayText()`, skip wrapping `wss://...` URLs in `[...]`.

- [ ] **Step 4: Run tests to verify pass**

Run: `bash android-app/test.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add android-app/src/main/java/com/revdesk/client/Protocol.java android-app/src/main/java/com/revdesk/client/SavedHostsStore.java android-app/src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java android-app/src/test/java/com/revdesk/client/SavedHostsTest.java
git commit -m "feat(android): add wss endpoint parser and tunnel secret validation"
```

---

### Task 5: `WebSocketStream.java` (Pure Java RFC 6455 Client + API 25-safe Base64)

**Files:**
- Create: `android-app/src/main/java/com/revdesk/client/WebSocketStream.java`
- Create: `android-app/src/test/java/com/revdesk/client/WebSocketStreamTest.java`
- Modify: `android-app/test.sh`

**Interfaces:**
- Consumes: `Protocol.Endpoint`, `Protocol.MAX_WS_MESSAGE_BYTES`
- Produces:
  - `public final class WebSocketStream implements Closeable`:
    - `public static WebSocketStream connect(Protocol.Endpoint endpoint, int connectTimeoutMs, int readTimeoutMs) throws IOException`
    - `public InputStream getInputStream()`
    - `public OutputStream getOutputStream()`
    - `public void setSoTimeout(int timeoutMs) throws IOException`
    - `public void close() throws IOException`
    - `static String base64Encode(byte[] input)` (package-private, RFC 4648 without `java.util.Base64`)
    - `static String computeAcceptKey(String key)` (package-private, SHA-1 + `base64Encode`)
    - `static void writeClientFrame(OutputStream out, int opcode, byte[] payload, int offset, int length, SecureRandom rng) throws IOException` (package-private)

- [ ] **Step 1: Write failing `WebSocketStreamTest.java` and register it in `android-app/test.sh`**

Test cases:
1. `base64Encode` matches RFC 4648 vectors (`""`, `"f"`, `"fo"`, `"foo"`, `"foob"`, `"fooba"`, `"foobar"`, 16-byte nonce, 20-byte SHA-1 RFC 6455 vector `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=` → `computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==")`).
2. Loopback mini RFC 6455 server: handshake succeeds, rejects bad `Sec-WebSocket-Accept`.
3. Binary frame round-trip for lengths `0`, `125`, `126`, `70_000` (tests 7-bit, 16-bit, and 64-bit length encoding + masking).
4. Fragmented binary message (`0x02` FIN=0 → interleaved `PING` `0x09` → `0x00` FIN=1) reassembles payload intact AND server receives automatic `PONG` `0x0A` with identical ping body.
5. Rejects `ws://example.com` and `ws://1.2.3.4:47911` before opening any socket.
6. Rejects server `text` frame (`0x01`) with `IOException`.
7. Rejects declared payload length `> Protocol.MAX_WS_MESSAGE_BYTES` with `IOException` without allocating > 2 MB.

- [ ] **Step 2: Run `bash android-app/test.sh` to verify failure**

Expected: FAIL (`cannot find symbol: class WebSocketStream`).

- [ ] **Step 3: Implement `WebSocketStream.java`**

Implementation highlights (clean, zero external deps, `--release 8 -Xlint:all -Werror`):
- For `endpoint.secure == true`: create `SSLSocket` via `SSLSocketFactory.getDefault().createSocket()`, connect with `connectTimeoutMs`, set `readTimeoutMs`, apply `SSLParameters.setEndpointIdentificationAlgorithm("HTTPS")` when supported (catch `NoSuchMethodError` / verify session hostname via `HttpsURLConnection.getDefaultHostnameVerifier().verify(endpoint.host, session)` on API 23!).
- For `endpoint.secure == false`: check `Protocol.isLoopbackHost(endpoint.host)` again (defense-in-depth) before opening plain `Socket`.
- Send HTTP/1.1 Upgrade request (`GET <path> HTTP/1.1`, `Host`, `Upgrade: websocket`, `Connection: Upgrade`, `Sec-WebSocket-Key`, `Sec-WebSocket-Version: 13`), read headers byte-by-byte up to `\r\n\r\n` (cap 16 KB), require status `101` and exact `Sec-WebSocket-Accept`.
- `InputStream` implementation:
  - Decodes RFC 6455 frames cleanly (reject masked frames from server? RFC 6455 requires unmasked server frames; reject RSV bits != 0).
  - Handles `0x08` (`Close` → EOF), `0x09` (`Ping` → echo `Pong` `0x0A` via `writeLock`), `0x0A` (`Pong` → ignore), `0x01` (`Text` → throw `IOException`), `0x02` (`Binary`), `0x00` (`Continuation`).
  - Buffers up to `Protocol.MAX_WS_MESSAGE_BYTES` and serves `read()` / `read(byte[], int, int)` cleanly to `Protocol.ControlFrameReader`.
  - Preserves `SocketTimeoutException` on idle `read()` so `ControlClient`'s `deadAfter` tick continues working identically to raw TCP!
- `OutputStream` implementation:
  - Every `write(b, off, len)` sends one masked binary frame (`0x82`) under `writeLock`.
- `close()` sends a best-effort masked `Close` (`0x88`) frame and closes the underlying socket.

- [ ] **Step 4: Run `bash android-app/test.sh`**

Expected: PASS (all existing + 7 new `WebSocketStreamTest` cases, zero warnings).

- [ ] **Step 5: Commit**

```bash
git add android-app/src/main/java/com/revdesk/client/WebSocketStream.java android-app/src/test/java/com/revdesk/client/WebSocketStreamTest.java android-app/test.sh
git commit -m "feat(android): add zero-dependency RFC 6455 WebSocketStream client"
```

---

### Task 6: Integrate `WebSocketStream` into `ControlClient.java` + Loopback Test

**Files:**
- Modify: `android-app/src/main/java/com/revdesk/client/ControlClient.java`
- Modify: `android-app/src/test/java/com/revdesk/client/ClientLoopbackTest.java`

**Interfaces:**
- Consumes: `Protocol.Endpoint`, `Protocol.isValidTunnelSecret`, `WebSocketStream`
- Produces: `ControlClient.connect(Protocol.Endpoint endpoint, String secret, int udpPort, int reqWidth, int reqHeight, int reqFps, int reqBitrateKbps, boolean preferTcp, boolean touchInput, boolean audioCap, boolean remoteMode, Listener listener)`

- [ ] **Step 1: Add failing WebSocket end-to-end session test in `ClientLoopbackTest.java`**

Spin up a mini loopback RFC 6455 server on `127.0.0.1:0`, connect `ControlClient` with `Protocol.parseEndpoint("ws://127.0.0.1:" + port, 443)` and passphrase `"revdesk-ws-test-2026"`, verify full `HELLO → CHALLENGE → AUTH_PROOF → AUTH_OK → VIDEO_CONFIG → TCP_VIDEO_FRAME → PING/PONG → INPUT → DISCONNECT` round-trip, and verify 6-digit PIN `"123456"` throws `IllegalArgumentException`.

- [ ] **Step 2: Run `bash android-app/test.sh` to verify failure**

Expected: FAIL (`cannot find symbol: method connect(Endpoint, ...)`).

- [ ] **Step 3: Update `ControlClient.java`**

Add `Connection` support for `boolean useWebSocket` and `boolean secureWebSocket` + `String wsPath`, hold `Closeable transportResource` (either `Socket` or `WebSocketStream`), validate secret via `Protocol.isValidTunnelSecret` when `useWebSocket`, force `preferTcp = true`, `udpPort = 0`, `remoteMode = true`, and pass `InetAddress.getByName(host)` / `null` (handled cleanly by `onAuthenticated`) when `useWebSocket`.

- [ ] **Step 4: Run `bash android-app/test.sh`**

Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add android-app/src/main/java/com/revdesk/client/ControlClient.java android-app/src/test/java/com/revdesk/client/ClientLoopbackTest.java
git commit -m "feat(android): connect ControlClient over wss WebSocket endpoints"
```

---

### Task 7: Android UI Updates for `wss://` Endpoints + Build & Install APK

**Files:**
- Modify: `android-app/res/values/strings.xml`
- Modify: `android-app/res/layout/activity_main.xml`
- Modify: `android-app/src/main/java/com/revdesk/client/MainActivity.java`

- [ ] **Step 1: Update strings & hints**

Update `host_hint` to `"IP LAN / VPN / wss://..."`, `saved_hosts_empty` to mention `wss://`, add `pin_label_tunnel` (`"Passphrase Tunnel"`), `pin_hint_tunnel` (`"Minimal 12 karakter dari RevDesk Mac"`), and `tunnel_transport_note` (`"WSS :443 otomatis memakai TCP + TLS"`).

- [ ] **Step 2: Update `MainActivity.java`**

1. On `hostInput` text change: detect `Protocol.Endpoint ep = Protocol.parseEndpoint(raw, port)`.
   - If `ep != null && ep.useWebSocket`: auto-check `remoteCheck`, lock `remoteCheck` ON while `wss://`, select `transportTcp` and disable `transportUdp`, hide `publicIpWarning`, switch `pinLabel`/`pinInput` to **Passphrase Tunnel** (`TYPE_CLASS_TEXT | TYPE_TEXT_VARIATION_VISIBLE_PASSWORD` / masked `TYPE_TEXT_VARIATION_PASSWORD` so 12+ chars are easy to enter on tablet), auto-fill port `443` when empty or `47910`, and default `30 fps` / `1000 kbps` / audio off when switching from non-WS to WS.
   - If switching back to non-WS: re-enable `transportUdp` and restore existing `updatePinInputMode()` & `updatePublicIpWarning()` logic.
2. In `onConnectClicked()` and `startSession()`: parse with `Protocol.parseEndpoint(...)`, validate with `Protocol.isValidTunnelSecret(...)` for WS endpoints, store `endpoint` in `Request`, and call `control.connect(request.endpoint, ...)`.
3. In `promptSaveHost()` and saved host tap handler: preserve `wss://...` URL and `port = 443` with `remotePreset = true`.

- [ ] **Step 3: Build & test APK**

Run: `bash android-app/test.sh && bash android-app/build.sh`
Expected: All JVM tests pass; APK builds and signs cleanly (`v1`/`v2`/`v3`).

- [ ] **Step 4: Install APK on SM-T285 and inspect connect panel**

Run: `~/Library/Android/sdk/platform-tools/adb install -r android-app/build/RevDesk-SM-T285.apk`
Launch app and capture screenshot to verify no clipped/overlapping labels.

- [ ] **Step 5: Commit**

```bash
git add android-app/res/values/strings.xml android-app/res/layout/activity_main.xml android-app/src/main/java/com/revdesk/client/MainActivity.java
git commit -m "feat(android): support wss Cloudflare Tunnel URLs in connect UI"
```

---

### Task 8: Docs, `cloudflared` Setup & Live Field Verification (`STARBUCKS WIFI`)

**Files:**
- Modify: `README.md`
- Modify: `docs/superpowers/specs/2026-12-24-cloudflare-tunnel-wss-design.md`

- [ ] **Step 1: Update `README.md` and spec status**

Document:
- Instalasi `brew install cloudflared`.
- Quick Tunnel (`revdesk-host --tunnel` atau switch **Cloudflare Tunnel** di `RevDesk.app`).
- Named Tunnel (token via `CLOUDFLARED_TUNNEL_TOKEN` atau `--tunnel-name NAMA` dengan `~/.cloudflared/config.yml`).
- Cara sambung dari SM-T285 (`wss://...`, passphrase ≥ 12 karakter, `15–30 fps`, `0,5–1 Mbps`, tanpa perlu ZeroTier).
- Batasan *fair use* Cloudflare & kepatuhan kebijakan Wi-Fi.
- Jumlah test Swift & Java terbaru.

- [ ] **Step 2: Commit docs**

```bash
git add README.md docs/superpowers/specs/2026-12-24-cloudflare-tunnel-wss-design.md
git commit -m "docs: document Cloudflare Tunnel WSS mode and setup guide"
```

- [ ] **Step 3: Full verification pass**

Run:
```bash
cd mac-host && swift test && swift build -c release && bash build-app.sh
cd .. && bash android-app/test.sh && bash android-app/build.sh
```
Check `cloudflared` install (with user confirmation!) via `brew install cloudflared`, start `RevDesk` with Quick Tunnel on Mac (hotspot), connect SM-T285 on **`STARBUCKS WIFI`** (ZeroTier OFF) to the generated `wss://*.trycloudflare.com` URL, and verify live streaming, touch, optional audio, reconnect, and LAN non-regression.
