import Darwin
import Foundation
import RevDeskCore

public enum NetworkInfo {
    public struct Interface: Equatable, Sendable {
        public let name: String
        public let address: String
    }

    public struct ClassifiedAddress: Equatable, Sendable {
        public let name: String
        public let address: String
        public let kind: AddressClassifier.Kind
        public let isIPv6: Bool
    }

    private static let ignoredPrefixes = ["bridge", "awdl", "llw", "anpi", "ap", "nan"]

    /// IPv4 addresses the tablet can reach on local Wi-Fi/Ethernet (skips VPN tunnels and bridges).
    public static func lanAddresses() -> [Interface] {
        allAddresses()
            .filter { $0.kind == .lan && !$0.isIPv6 }
            .map { Interface(name: $0.name, address: $0.address) }
    }

    /// VPN / overlay tunnel addresses (ZeroTier, WireGuard, utun*, CGNAT, IPv6 ULA).
    public static func vpnAddresses() -> [ClassifiedAddress] {
        allAddresses().filter { $0.kind == .vpn }
    }

    /// All reachable non-loopback LAN and VPN addresses (IPv4 and non-link-local IPv6).
    public static func allAddresses() -> [ClassifiedAddress] {
        var result = [ClassifiedAddress]()
        var seen = Set<String>()
        forEachInterface { name, flags, address in
            let family = address.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6),
                  flags & IFF_LOOPBACK == 0,
                  !ignoredPrefixes.contains(where: name.hasPrefix)
            else { return }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { return }
            let raw = String(cString: host)
            let stripped = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
            let isIPv6 = family == UInt8(AF_INET6)
            if isIPv6 && stripped.lowercased().hasPrefix("fe80:") { return }
            let kind = AddressClassifier.classify(interface: name, address: stripped)
            guard kind == .lan || kind == .vpn else { return }
            let key = "\(name)|\(stripped)"
            guard seen.insert(key).inserted else { return }
            result.append(ClassifiedAddress(name: name, address: stripped, kind: kind, isIPv6: isIPv6))
        }
        return result.sorted {
            let lhsRank = ($0.kind == .lan ? 0 : 1, $0.isIPv6 ? 1 : 0, $0.name.hasPrefix("en") ? 0 : 1, $0.name, $0.address)
            let rhsRank = ($1.kind == .lan ? 0 : 1, $1.isIPv6 ? 1 : 0, $1.name.hasPrefix("en") ? 0 : 1, $1.name, $1.address)
            return lhsRank < rhsRank
        }
    }

    /// AWDL (AirDrop / Continuity) makes the Mac's Wi-Fi radio hop channels about once a second,
    /// which shows up as periodic 30–100 ms stalls in any real-time Wi-Fi stream.
    public static var isAwdlActive: Bool {
        var active = false
        forEachInterface { name, flags, _ in
            if name == "awdl0", flags & IFF_UP != 0, flags & IFF_RUNNING != 0 { active = true }
        }
        return active
    }

    private static func forEachInterface(_ body: (String, Int32, UnsafeMutablePointer<sockaddr>) -> Void) {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, let address = entry.pointee.ifa_addr else { continue }
            body(String(cString: entry.pointee.ifa_name), flags, address)
        }
    }
}
