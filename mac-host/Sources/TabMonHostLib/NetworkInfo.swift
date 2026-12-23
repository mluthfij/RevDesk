import Darwin
import Foundation

public enum NetworkInfo {
    public struct Interface: Equatable, Sendable {
        public let name: String
        public let address: String
    }

    /// IPv4 addresses the tablet can reach (skips loopback, VPN tunnels, bridges and AWDL).
    public static func lanAddresses() -> [Interface] {
        var result = [Interface]()
        forEachInterface { name, flags, address in
            guard address.pointee.sa_family == UInt8(AF_INET), flags & IFF_LOOPBACK == 0,
                  !["utun", "bridge", "awdl", "llw", "anpi", "ap"].contains(where: name.hasPrefix)
            else { return }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { return }
            result.append(Interface(name: name, address: String(cString: host)))
        }
        return result.sorted { ($0.name.hasPrefix("en") ? 0 : 1, $0.name) < ($1.name.hasPrefix("en") ? 0 : 1, $1.name) }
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
