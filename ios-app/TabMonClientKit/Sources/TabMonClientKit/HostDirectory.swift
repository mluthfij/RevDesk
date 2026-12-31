import Foundation
import RevDeskCore

public extension HostInputFeatures {
    /// The host runs on Windows (matches Android `Protocol.FEATURE_WINDOWS_HOST = 1 << 4`).
    static let windowsHost = HostInputFeatures(rawValue: 1 << 4)
}

/// Pure helpers for the home hub: local display aliases that survive reconnects, one-time
/// auto-connect default-off migration, honest reachability statuses, and endpoint formatting.
public enum HostDirectory {
    public static let autoConnectKey = "revdesk.autoConnect"
    public static let autoConnectMigratedKey = "revdesk.autoConnectV2"
    public static let hostAliasesKey = "revdesk.hostAliases"
    public static let maxAliasLength = 48

    public enum Status: Int, Equatable, Sendable {
        case offline = 0
        case saved = 1
        case online = 2
        case connected = 3

        public var label: String {
            switch self {
            case .connected: return "Connected"
            case .online: return "Online"
            case .saved: return "Saved"
            case .offline: return "Offline"
            }
        }

        public var isPositive: Bool { self == .connected || self == .online }
    }

    public static func shouldAutoConnect(migrated: Bool, storedValue: Bool) -> Bool {
        migrated && storedValue
    }

    public static func normalizeAlias(_ raw: String?) -> String {
        guard let raw else { return "" }
        var cleaned = raw
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
        while cleaned.contains("  ") {
            cleaned = cleaned.replacingOccurrences(of: "  ", with: " ")
        }
        if cleaned.count > maxAliasLength {
            cleaned = String(cleaned.prefix(maxAliasLength)).trimmingCharacters(in: .whitespaces)
        }
        return cleaned
    }

    public static func resolveDisplayName(hostIdHex: String?, fallbackName: String?, aliases: [String: String]) -> String {
        if let id = hostIdHex?.lowercased(), !id.isEmpty, let alias = aliases[id], !alias.isEmpty {
            return alias
        }
        let fallback = normalizeAlias(fallbackName)
        return fallback.isEmpty ? "Host" : fallback
    }

    public static func withAlias(_ existing: [String: String], hostIdHex: String, rawAlias: String) -> [String: String] {
        var next = existing
        let key = hostIdHex.lowercased()
        guard !key.isEmpty else { return next }
        let alias = normalizeAlias(rawAlias)
        if alias.isEmpty {
            next.removeValue(forKey: key)
        } else {
            next[key] = alias
        }
        return next
    }

    public static func withoutAlias(_ existing: [String: String], hostIdHex: String) -> [String: String] {
        var next = existing
        next.removeValue(forKey: hostIdHex.lowercased())
        return next
    }

    /// Truthful status: remote/USB endpoints that Bonjour cannot probe show Saved rather than Offline.
    public static func statusOf(connected: Bool, discoveredOnLan: Bool, kind: String?) -> Status {
        if connected { return .connected }
        if discoveredOnLan { return .online }
        if let kind = kind?.uppercased(), kind == "VPN" || kind == "WSS" || kind == "USB" {
            return .saved
        }
        return .offline
    }

    public static func endpointSummary(host: String, port: UInt16, kind: String?) -> String {
        let upper = kind?.uppercased() ?? ""
        if upper == "USB" { return "USB cable · :\(port)" }
        if host.isEmpty { return upper }
        let lower = host.lowercased()
        let addr: String
        if lower.hasPrefix("wss://") || lower.hasPrefix("ws://") {
            addr = host
        } else {
            let formatted = host.contains(":") ? "[\(host)]" : host
            addr = port > 0 ? "\(formatted):\(port)" : formatted
        }
        return upper.isEmpty ? addr : "\(upper) · \(addr)"
    }
}
