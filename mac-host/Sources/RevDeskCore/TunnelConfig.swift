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
        let pattern = #"https://([a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?\.trycloudflare\.com)(?![a-zA-Z0-9-]|\.[a-zA-Z0-9])"#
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
