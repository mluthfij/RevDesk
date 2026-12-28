import Foundation

/// Pairing payload encoded into QR codes displayed by RevDesk on Mac and scanned by SM-T285.
///
/// One QR carries every route the host is reachable on, with the one shared secret:
/// `revdesk://connect?mode=…&host=…&port=…&secret=…&r=usb,127.0.0.1,47910&r=lan,192.168.1.42,47910&r=wss,wss%3A%2F%2F…,443`
/// The tablet tries the `r` routes in order until one connects. `mode/host/port` repeat the first
/// route so tablets that predate `r` still connect on that one route.
public struct QrPayload: Equatable, Sendable {
    public struct Route: Equatable, Sendable {
        public let mode: Mode
        public let host: String
        public let port: UInt16

        public init(mode: Mode, host: String, port: UInt16) {
            self.mode = mode
            self.host = host
            self.port = port
        }
    }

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
    /// Every route, first one = mode/host/port. Routes whose secret rules fail are dropped.
    public let routes: [Route]

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    public init(mode: Mode, host: String, port: UInt16, secret: String) {
        self.mode = mode
        self.host = AddressClassifier.normalizeHost(host)
        self.port = port
        self.secret = secret
        self.routes = [Route(mode: mode, host: AddressClassifier.normalizeHost(host), port: port)]
    }

    /// All-in-one payload. Returns nil when no route is valid for `secret`.
    public init?(routes: [Route], secret: String) {
        var valid: [Route] = []
        for route in routes {
            guard let n = QrPayload(mode: route.mode, host: route.host, port: route.port, secret: secret).normalized(),
                  !valid.contains(where: { $0.mode == n.mode && $0.host == n.host && $0.port == n.port })
            else { continue }
            valid.append(Route(mode: n.mode, host: n.host, port: n.port))
        }
        guard let first = valid.first else { return nil }
        self.mode = first.mode
        self.host = first.host
        self.port = first.port
        self.secret = secret
        self.routes = valid
    }

    public func encodeURI() -> String? {
        guard let normalized = normalized() else { return nil }
        var parts = [
            "mode=\(normalized.mode.rawValue)",
            "host=\(Self.percentEncode(normalized.host))",
            "port=\(normalized.port)",
            "secret=\(Self.percentEncode(normalized.secret))",
        ]
        if routes.count > 1 {
            for route in routes {
                parts.append("r=\(route.mode.rawValue),\(Self.percentEncode(route.host)),\(route.port)")
            }
        }
        return "revdesk://connect?\(parts.joined(separator: "&"))"
    }

    public static func decodeURI(_ raw: String) -> QrPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("revdesk://connect?"),
              let queryStart = trimmed.firstIndex(of: "?")
        else { return nil }
        let query = trimmed[trimmed.index(after: queryStart)...]
        var params: [String: String] = [:]
        var rawRoutes: [String] = []
        for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let eq = pair.firstIndex(of: "=") else { return nil }
            let key = String(pair[..<eq]).lowercased()
            let rawValue = String(pair[pair.index(after: eq)...])
            if key == "r" {
                rawRoutes.append(rawValue)  // fields are percent-decoded one by one below
                continue
            }
            guard let value = rawValue.removingPercentEncoding else { return nil }
            params[key] = value
        }
        if !rawRoutes.isEmpty, let secret = params["secret"], !secret.isEmpty {
            var routes: [Route] = []
            for raw in rawRoutes {
                let f = raw.split(separator: ",", omittingEmptySubsequences: false)
                guard f.count == 3, let mode = Mode(rawValue: String(f[0]).lowercased()),
                      let host = String(f[1]).removingPercentEncoding, !host.isEmpty,
                      let port = UInt16(f[2]), port >= 1
                else { continue }
                routes.append(Route(mode: mode, host: host, port: port))
            }
            if let multi = QrPayload(routes: routes, secret: secret) { return multi }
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
