import Darwin
import Foundation

/// Pure network-address normalization and classification shared by CLI, menu bar UI, and tests.
public enum AddressClassifier {
    public enum Kind: Equatable, Sendable {
        case lan
        case vpn
        case loopback
        case publicAddr
        case hostname
    }

    private static let vpnPrefixes = ["utun", "zt", "feth", "tun", "tap", "wg"]

    /// Trims whitespace and strips surrounding brackets from IPv6 literals (`[fd00::1]` → `fd00::1`).
    public static func normalizeHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    public static func isPrivateOrOverlay(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return true }
        return classify(interface: nil, address: host) != .publicAddr
    }

    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost).lowercased()
        guard !host.isEmpty else { return false }
        return host == "localhost" || classify(interface: nil, address: host) == .loopback
    }

    public static func classify(interface: String?, address rawAddress: String) -> Kind {
        let stripped = normalizeHost(rawAddress)
        let address = stripped.split(separator: "%", maxSplits: 1).first.map(String.init) ?? stripped

        if let iface = interface, vpnPrefixes.contains(where: { iface.hasPrefix($0) }) {
            return .vpn
        }

        if let octets = parseIPv4(address) {
            let a = octets.0, b = octets.1
            if a == 127 { return .loopback }
            if a == 100 && b >= 64 && b <= 127 { return .vpn }  // RFC 6598 CGNAT / overlay VPN range
            if a == 10 { return .lan }
            if a == 172 && b >= 16 && b <= 31 { return .lan }
            if a == 192 && b == 168 { return .lan }
            if a == 169 && b == 254 { return .lan }  // link-local
            return .publicAddr
        }

        if let bytes = parseIPv6(address) {
            if isIPv6Loopback(bytes) { return .loopback }
            if (bytes[0] & 0xFE) == 0xFC { return .vpn }  // RFC 4193 ULA (fc00::/7)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return .lan }  // fe80::/10 link-local
            return .publicAddr
        }

        return .hostname
    }

    public static func parseIPv4(_ address: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        var addr = in_addr()
        guard address.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        let value = UInt32(bigEndian: addr.s_addr)
        return (
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    private static func parseIPv6(_ address: String) -> [UInt8]? {
        var addr = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    private static func isIPv6Loopback(_ bytes: [UInt8]) -> Bool {
        for i in 0..<15 where bytes[i] != 0 { return false }
        return bytes[15] == 1
    }
}

/// Transport and auth-limiting thresholds tuned separately for local Wi-Fi and cross-network WAN.
public struct RemotePolicy: Equatable, Sendable {
    public let staleAfterNs: UInt64
    public let handshakeTimeoutNs: UInt64
    public let maxTcpInflightBytes: Int
    public let maxTcpAudioInflightBytes: Int
    public let authMaxFailures: Int
    public let authCooldownMs: UInt64

    public static func forMode(remote: Bool) -> RemotePolicy {
        if remote {
            return RemotePolicy(
                staleAfterNs: 12_000_000_000,
                handshakeTimeoutNs: 20_000_000_000,
                maxTcpInflightBytes: 192 * 1_024,
                maxTcpAudioInflightBytes: 208 * 1_024,
                authMaxFailures: 3,
                authCooldownMs: 120_000
            )
        }
        // 8 s, not 4: busy Wi-Fi often stalls for a few seconds and recovers, and a session that
        // waits it out keeps the keys typed meanwhile instead of losing them in a reconnect.
        return RemotePolicy(
            staleAfterNs: 8_000_000_000,
            handshakeTimeoutNs: 10_000_000_000,
            maxTcpInflightBytes: 96 * 1_024,
            maxTcpAudioInflightBytes: 112 * 1_024,
            authMaxFailures: 5,
            authCooldownMs: 30_000
        )
    }

    /// Loopback TCP (`adb reverse` USB cable) drains fast enough for full 60 fps high-bitrate frames
    /// without hitting the LAN 96 KB TCP fallback cap, while keeping LAN/remote/tunnel policies untouched.
    public static func forLoopbackTcp() -> RemotePolicy {
        RemotePolicy(
            staleAfterNs: 4_000_000_000,
            handshakeTimeoutNs: 10_000_000_000,
            maxTcpInflightBytes: 512 * 1_024,
            maxTcpAudioInflightBytes: 528 * 1_024,
            authMaxFailures: 5,
            authCooldownMs: 30_000
        )
    }
}
