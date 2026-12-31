import Foundation
import Security
import TabMonClientKit
import UIKit

/// A host this device has paired with: how to reach it again, its kind, and pairing date.
struct SavedMac: Codable, Identifiable, Equatable {
    /// The host's pairing id (hex), or "host:port" for a host that does not remember devices.
    var id: String
    var name: String
    var routes: [SavedRoute]
    var lastUsed: Date
    var pairedAt: Date
    var remotePreset: Bool

    struct SavedRoute: Codable, Equatable {
        /// "lan", "remote", "wss", or "usb", as in the QR code.
        var mode: String
        var host: String
        var port: UInt16
    }

    init(id: String, name: String, routes: [SavedRoute], lastUsed: Date = Date(),
         pairedAt: Date = Date(), remotePreset: Bool = false) {
        self.id = id
        self.name = name
        self.routes = routes
        self.lastUsed = lastUsed
        self.pairedAt = pairedAt
        self.remotePreset = remotePreset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        routes = try c.decode([SavedRoute].self, forKey: .routes)
        lastUsed = try c.decodeIfPresent(Date.self, forKey: .lastUsed) ?? Date()
        pairedAt = try c.decodeIfPresent(Date.self, forKey: .pairedAt) ?? lastUsed
        remotePreset = try c.decodeIfPresent(Bool.self, forKey: .remotePreset) ?? false
    }

    var primaryRoute: SavedRoute? { routes.first }

    var lastKind: String {
        switch primaryRoute?.mode.lowercased() {
        case "usb": return "USB"
        case "wss": return "WSS"
        case "remote": return "VPN"
        default: return "LAN"
        }
    }

    var findsOnLan: Bool { lastKind == "LAN" }
}

/// A manually saved host (before or without pairing keys), matching Android's `SavedHostsStore`.
struct SavedManualHost: Codable, Identifiable, Equatable {
    var id: String { "\(host.lowercased()):\(port)" }
    var label: String
    var host: String
    var port: UInt16
    var remotePreset: Bool

    var mode: ConnectMode {
        let lower = host.lowercased()
        if lower.hasPrefix("wss://") || lower.hasPrefix("ws://") { return .wss }
        if AddressClassifier.isLoopbackHost(host) { return .usb }
        return remotePreset ? .remote : .lan
    }

    var endpointSummary: String {
        let kind: String
        switch mode {
        case .wss: kind = "WSS"
        case .usb: kind = "USB"
        case .remote: kind = "VPN"
        case .lan: kind = "LAN"
        }
        return HostDirectory.endpointSummary(host: host, port: port, kind: kind)
    }
}

/// This device's pairing identity, paired hosts (keys in Keychain), aliases, and manual saved hosts.
final class PairedMacsStore: PairingKeyStore, @unchecked Sendable {
    @MainActor static let shared = PairedMacsStore()

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private static let deviceIdKey = "revdesk.deviceId"
    private static let legacyDeviceIdKey = "tabmon.deviceId"
    private static let savedKey = "revdesk.pairedHosts"
    private static let legacySavedKey = "tabmon.savedMacs"
    private static let manualHostsKey = "revdesk.manualHosts"
    private static let keychainService = "com.revdesk.client.pairing"

    /// The host's name and id from the last successful pairing-aware login (control thread).
    var onAuthenticated: ((Data, String, PairingStatus) -> Void)?

    let deviceId: Data
    /// Read once on the main thread: the control thread asks for it during the handshake.
    let deviceName: String

    @MainActor
    init() {
        let idiomName = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        deviceName = DevicePairing.sanitizeName(UIDevice.current.name, fallback: idiomName)
        let storedHex = defaults.string(forKey: Self.deviceIdKey) ?? defaults.string(forKey: Self.legacyDeviceIdKey)
        if let hex = storedHex, let id = DevicePairing.data(hex: hex), id.count == 16 {
            deviceId = id
        } else {
            deviceId = PairingCrypto.randomBytes(16)
            defaults.set(DevicePairing.hex(deviceId), forKey: Self.deviceIdKey)
        }
    }

    // MARK: PairingKeyStore

    func key(forHost hostId: Data) -> Data? {
        var query = baseQuery(hostId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    func paired(hostId: Data, hostName: String, deviceKey: Data) {
        SecItemDelete(baseQuery(hostId) as CFDictionary)
        var query = baseQuery(hostId)
        query[kSecValueData as String] = deviceKey
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrLabel as String] = "RevDesk · \(hostName)"
        SecItemAdd(query as CFDictionary, nil)
    }

    func forgotten(hostId: Data) {
        SecItemDelete(baseQuery(hostId) as CFDictionary)
    }

    func authenticated(hostId: Data, hostName: String, status: PairingStatus) {
        onAuthenticated?(hostId, hostName, status)
    }

    func hasKey(forHostIdHex hex: String) -> Bool {
        DevicePairing.data(hex: hex).map { key(forHost: $0) != nil } ?? false
    }

    private func baseQuery(_ hostId: Data) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: DevicePairing.hex(hostId),
        ]
    }

    // MARK: Paired hosts

    var savedMacs: [SavedMac] {
        lock.withLock {
            let data = defaults.data(forKey: Self.savedKey) ?? defaults.data(forKey: Self.legacySavedKey)
            guard let data, let list = try? JSONDecoder().decode([SavedMac].self, from: data) else { return [] }
            return list.sorted { $0.lastUsed > $1.lastUsed }
        }
    }

    func save(_ mac: SavedMac) {
        var list = savedMacs.filter { $0.id != mac.id }
        list.insert(mac, at: 0)
        if list.count > 12 { list.removeLast(list.count - 12) }
        write(list)
    }

    func remove(id: String) {
        if let hostId = DevicePairing.data(hex: id), hostId.count == 16 { forgotten(hostId: hostId) }
        write(savedMacs.filter { $0.id != id })
        setAliases(HostDirectory.withoutAlias(aliases, hostIdHex: id))
    }

    private func write(_ list: [SavedMac]) {
        lock.withLock {
            if let data = try? JSONEncoder().encode(list) {
                defaults.set(data, forKey: Self.savedKey)
            }
        }
    }

    // MARK: Local display aliases

    var aliases: [String: String] {
        lock.withLock {
            (defaults.dictionary(forKey: HostDirectory.hostAliasesKey) as? [String: String]) ?? [:]
        }
    }

    func setAliases(_ map: [String: String]) {
        lock.withLock {
            defaults.set(map, forKey: HostDirectory.hostAliasesKey)
        }
    }

    // MARK: Manual saved hosts

    var manualHosts: [SavedManualHost] {
        lock.withLock {
            guard let data = defaults.data(forKey: Self.manualHostsKey),
                  let list = try? JSONDecoder().decode([SavedManualHost].self, from: data) else { return [] }
            return list
        }
    }

    func upsertManualHost(_ host: SavedManualHost) {
        var list = manualHosts.filter { $0.id != host.id }
        list.insert(host, at: 0)
        if list.count > 20 { list.removeLast(list.count - 20) }
        writeManualHosts(list)
    }

    func removeManualHost(id: String) {
        writeManualHosts(manualHosts.filter { $0.id != id })
    }

    private func writeManualHosts(_ list: [SavedManualHost]) {
        lock.withLock {
            if let data = try? JSONEncoder().encode(list) {
                defaults.set(data, forKey: Self.manualHostsKey)
            }
        }
    }

    // MARK: Auto-connect migration (default OFF)

    var autoConnect: Bool {
        let migrated = defaults.bool(forKey: HostDirectory.autoConnectMigratedKey)
        let stored = defaults.bool(forKey: HostDirectory.autoConnectKey)
        let resolved = HostDirectory.shouldAutoConnect(migrated: migrated, storedValue: stored)
        if !migrated {
            defaults.set(true, forKey: HostDirectory.autoConnectMigratedKey)
            defaults.set(false, forKey: HostDirectory.autoConnectKey)
        }
        return resolved
    }

    func setAutoConnect(_ enabled: Bool) {
        defaults.set(true, forKey: HostDirectory.autoConnectMigratedKey)
        defaults.set(enabled, forKey: HostDirectory.autoConnectKey)
    }
}
