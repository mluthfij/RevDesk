import Foundation

/// Pairing payload encoded into QR codes displayed by TabMon on Mac and scanned by SM-T285.
/// Format: `tabmon://connect?mode=<lan|remote|wss|usb>&host=<host-or-wss-url>&port=<port>&secret=<secret>`.
public struct QrPayload: Equatable, Sendable {
    public enum Mode: String, Equatable, Sendable {
        case lan
        case remote
        case wss
        case usb
    }

    public let mode: Mode
    public let host: String
    public let port: UInt16
    public let secret: String

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    public init(mode: Mode, host: String, port: UInt16, secret: String) {
        self.mode = mode
        self.host = AddressClassifier.normalizeHost(host)
        self.port = port
        self.secret = secret
    }

    public func encodeURI() -> String? {
        guard let normalized = normalized() else { return nil }
        let parts = [
            "mode=\(normalized.mode.rawValue)",
            "host=\(Self.percentEncode(normalized.host))",
            "port=\(normalized.port)",
            "secret=\(Self.percentEncode(normalized.secret))",
        ]
        return "tabmon://connect?\(parts.joined(separator: "&"))"
    }

    public static func decodeURI(_ raw: String) -> QrPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("tabmon://connect?"),
              let queryStart = trimmed.firstIndex(of: "?")
        else { return nil }
        let query = trimmed[trimmed.index(after: queryStart)...]
        var params: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let eq = pair.firstIndex(of: "=") else { return nil }
            let key = String(pair[..<eq]).lowercased()
            let rawValue = String(pair[pair.index(after: eq)...])
            guard let value = rawValue.removingPercentEncoding else { return nil }
            params[key] = value
        }
        guard let modeRaw = params["mode"], let mode = Mode(rawValue: modeRaw.lowercased()),
              let host = params["host"], !host.isEmpty,
              let secret = params["secret"], !secret.isEmpty
        else { return nil }
        let defaultPort: UInt16 = mode == .wss ? 443 : ProtocolConstants.defaultPort
        let port: UInt16
        if let portRaw = params["port"], !portRaw.isEmpty {
            guard let parsed = UInt16(portRaw), parsed >= 1 else { return nil }
            port = parsed
        } else {
            port = defaultPort
        }
        return QrPayload(mode: mode, host: host, port: port, secret: secret).normalized()
    }

    private func normalized() -> QrPayload? {
        guard port >= 1, !host.isEmpty else { return nil }
        switch mode {
        case .wss:
            guard TunnelConfig.isValidTunnelSecret(secret),
                  let endpoint = TunnelConfig.parseTunnelUrl(host)
            else { return nil }
            return QrPayload(mode: .wss, host: endpoint.urlString, port: endpoint.port, secret: secret)
        case .usb:
            guard PairingCrypto.isValidSecret(secret),
                  !host.contains("\r"), !host.contains("\n")
            else { return nil }
            let cleanHost = AddressClassifier.normalizeHost(host)
            guard AddressClassifier.isLoopbackHost(cleanHost) else { return nil }
            return QrPayload(mode: .usb, host: cleanHost, port: port, secret: secret)
        case .lan, .remote:
            guard PairingCrypto.isValidSecret(secret),
                  !host.contains("\r"), !host.contains("\n")
            else { return nil }
            let cleanHost = AddressClassifier.normalizeHost(host)
            guard !cleanHost.isEmpty else { return nil }
            return QrPayload(mode: mode, host: cleanHost, port: port, secret: secret)
        }
    }

    private static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }
}
