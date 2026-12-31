import CryptoKit
import Foundation

// MARK: - Remembered devices ("pairing")
//
// Backward compatible, opt-in extension of the v1 handshake. Only a tablet that sets
// `ClientCapabilities.pairing` in HELLO sends its identity and gets the longer CHALLENGE and
// AUTH_OK; older tablets and hosts keep the exact PIN-only exchange.
//
//   HELLO      11 bytes as before, then deviceId(16) · nameLen(1) · name(UTF-8, ≤ 40)
//   CHALLENGE  nonce(32) · flags(1, bit0 = "this device is remembered") · hostId(16)
//   AUTH_PROOF unchanged 32 bytes: HMAC(key, nonce || "revdesk-v1") where key is the device key
//              when the host remembers the device, otherwise UTF-8(PIN/passphrase)
//   AUTH_OK    16 bytes as before, then pairing(1) · hostId(16) · nameLen(1) · name(UTF-8, ≤ 63)
//
// After a successful PIN proof both sides derive the device key locally, so no new secret ever
// crosses the (unencrypted) wire:
//   deviceKey = HMAC-SHA256(key = UTF-8(PIN), "revdesk-pair-v1" || nonce || deviceId || hostId)

public extension ClientCapabilities {
    /// The tablet can remember this Mac and authenticate later with a device key instead of the PIN.
    static let pairing = ClientCapabilities(rawValue: 1 << 2)
}

public enum PairingStatus: UInt8, Sendable {
    /// Correct PIN, but the host does not remember devices (auto-save off): PIN again next time.
    case notSaved = 0
    /// Correct PIN and the host saved the device: the tablet should derive and store the key.
    case newlyPaired = 1
    /// The tablet proved the stored device key.
    case paired = 2
}

public struct HelloIdentity: Equatable, Sendable {
    public static let idSize = 16
    public static let maxNameBytes = 40
    public var deviceId: Data
    public var name: String

    public init(deviceId: Data, name: String) {
        self.deviceId = deviceId
        self.name = name
    }

    /// The bytes after HELLO's 11th byte, or nil when absent/malformed (then: PIN-only).
    public static func decode(helloPayload data: Data) -> HelloIdentity? {
        let bytes = [UInt8](data)
        let base = HelloPayload.size
        guard bytes.count >= base + idSize + 1 else { return nil }
        let id = Data(bytes[base..<(base + idSize)])
        let nameLen = Int(bytes[base + idSize])
        let nameStart = base + idSize + 1
        guard nameLen <= maxNameBytes, bytes.count >= nameStart + nameLen else { return nil }
        let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)
        return HelloIdentity(deviceId: id, name: DevicePairing.sanitizeName(name, fallback: "Tablet"))
    }

    public func encode() -> Data {
        var out = deviceId.prefix(Self.idSize)
        let nameBytes = DevicePairing.utf8Prefix(name, maxBytes: Self.maxNameBytes)
        out.append(UInt8(nameBytes.count))
        out.append(nameBytes)
        return out
    }
}

public struct PairingChallenge: Equatable, Sendable {
    public var nonce: Data
    public var knownDevice: Bool
    public var hostId: Data

    public init(nonce: Data, knownDevice: Bool, hostId: Data) {
        self.nonce = nonce
        self.knownDevice = knownDevice
        self.hostId = hostId
    }

    public func encode() -> Data {
        var out = nonce
        out.append(knownDevice ? 1 : 0)
        out.append(hostId.prefix(HelloIdentity.idSize))
        return out
    }
}

public struct AuthOkPairing: Equatable, Sendable {
    public static let maxNameBytes = 63
    public var status: PairingStatus
    public var hostId: Data
    public var hostName: String

    public init(status: PairingStatus, hostId: Data, hostName: String) {
        self.status = status
        self.hostId = hostId
        self.hostName = hostName
    }

    public func encode() -> Data {
        var out = Data([status.rawValue])
        out.append(hostId.prefix(HelloIdentity.idSize))
        let nameBytes = DevicePairing.utf8Prefix(hostName, maxBytes: Self.maxNameBytes)
        out.append(UInt8(nameBytes.count))
        out.append(nameBytes)
        return out
    }
}

public enum DevicePairing {
    public static let keyLabel = Data("revdesk-pair-v1".utf8)

    public static func deriveDeviceKey(secret: String, nonce: Data, deviceId: Data, hostId: Data) -> Data {
        var message = keyLabel
        message.append(nonce)
        message.append(deviceId)
        message.append(hostId)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(secret.utf8)))
        return Data(mac)
    }

    /// HMAC-SHA256(key = deviceKey, message = nonce || "revdesk-v1"): same shape as the PIN proof.
    public static func computeProof(deviceKey: Data, nonce: Data) -> Data {
        var message = nonce
        message.append(ProtocolConstants.authMessageSuffix)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: deviceKey)))
    }

    public static func verifyProof(deviceKey: Data, nonce: Data, proof: Data) -> Bool {
        let expected = computeProof(deviceKey: deviceKey, nonce: nonce)
        guard proof.count == expected.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(expected, proof) { diff |= a ^ b }
        return diff == 0
    }

    public static func sanitizeName(_ raw: String, fallback: String) -> String {
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(40))
    }

    /// UTF-8 bytes of `text`, cut at a character boundary so they fit `maxBytes`.
    public static func utf8Prefix(_ text: String, maxBytes: Int) -> Data {
        var out = Data()
        for ch in text {
            let bytes = Data(String(ch).utf8)
            if out.count + bytes.count > maxBytes { break }
            out.append(bytes)
        }
        return out
    }

    public static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    public static func data(hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}

// MARK: - Store

public struct PairedDevice: Codable, Equatable, Sendable {
    public var id: String          // hex deviceId
    public var name: String
    public var key: String         // base64 device key
    public var approvedAt: Date
    public var lastSeen: Date?
    /// "USB", "LAN", "VPN", "WSS" + transport, e.g. "USB · TCP".
    public var lastConnection: String?
    /// Distinct route kinds this device has successfully used (e.g. ["USB", "LAN", "WSS"]).
    public var knownConnections: [String]?

    public init(id: String, name: String, key: String, approvedAt: Date, lastSeen: Date? = nil,
                lastConnection: String? = nil, knownConnections: [String]? = nil) {
        self.id = id
        self.name = name
        self.key = key
        self.approvedAt = approvedAt
        self.lastSeen = lastSeen
        self.lastConnection = lastConnection
        self.knownConnections = knownConnections
    }
}

/// Remembered tablets plus this host's stable id, in one JSON file (0600) shared by RevDesk.app and
/// the revdesk-host CLI. Thread-safe.
public final class PairedDeviceStore: @unchecked Sendable {
    public static let maxDevices = 8

    private struct FileModel: Codable {
        var hostId: String
        var autoApprove: Bool?
        var devices: [PairedDevice]
    }

    private let url: URL?
    private let lock = NSLock()
    private var model: FileModel
    public var onChange: (() -> Void)?

    /// `url == nil` keeps everything in memory (tests).
    public init(url: URL?) {
        self.url = url
        var loaded: FileModel?
        if let url, let data = try? Data(contentsOf: url) {
            loaded = try? Self.decoder.decode(FileModel.self, from: data)
        }
        if let loaded, DevicePairing.data(hex: loaded.hostId)?.count == HelloIdentity.idSize {
            model = loaded
        } else {
            model = FileModel(hostId: DevicePairing.hex(PairingCrypto.randomBytes(HelloIdentity.idSize)),
                              autoApprove: true, devices: loaded?.devices ?? [])
            save()
        }
    }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("RevDesk", isDirectory: true).appendingPathComponent("paired-devices.json")
    }

    public var hostId: Data { lock.withLock { DevicePairing.data(hex: model.hostId) ?? Data(count: 16) } }

    public var autoApprove: Bool {
        get { lock.withLock { model.autoApprove ?? true } }
        set {
            lock.withLock { model.autoApprove = newValue }
            save()
        }
    }

    public var devices: [PairedDevice] { lock.withLock { model.devices } }

    public func key(for deviceId: Data) -> Data? {
        let id = DevicePairing.hex(deviceId)
        return lock.withLock { model.devices.first { $0.id == id } }.flatMap { Data(base64Encoded: $0.key) }
    }

    /// Saves (or re-keys) a device. Oldest-seen devices drop out past `maxDevices`.
    public func remember(deviceId: Data, name: String, key: Data, now: Date = Date()) {
        let id = DevicePairing.hex(deviceId)
        lock.withLock {
            let existing = model.devices.first { $0.id == id }
            model.devices.removeAll { $0.id == id }
            model.devices.append(PairedDevice(
                id: id, name: name, key: key.base64EncodedString(), approvedAt: now, lastSeen: now,
                lastConnection: existing?.lastConnection, knownConnections: existing?.knownConnections))
            while model.devices.count > Self.maxDevices {
                let oldest = model.devices.enumerated().min {
                    ($0.element.lastSeen ?? $0.element.approvedAt) < ($1.element.lastSeen ?? $1.element.approvedAt)
                }
                if let oldest { model.devices.remove(at: oldest.offset) }
            }
        }
        save()
    }

    private static let connectionOrder = ["USB", "LAN", "VPN", "WSS", "Internet"]

    public func markSeen(deviceId: Data, connection: String, now: Date = Date()) {
        let id = DevicePairing.hex(deviceId)
        lock.withLock {
            guard let i = model.devices.firstIndex(where: { $0.id == id }) else { return }
            model.devices[i].lastSeen = now
            model.devices[i].lastConnection = connection
            let kind = connection.split(separator: "·", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !kind.isEmpty {
                var known = Set(model.devices[i].knownConnections ?? [])
                known.insert(kind)
                model.devices[i].knownConnections = Self.connectionOrder.filter { known.contains($0) }
                    + known.subtracting(Self.connectionOrder).sorted()
            }
        }
        save()
    }

    public func rename(id: String, to name: String) {
        lock.withLock {
            guard let i = model.devices.firstIndex(where: { $0.id == id }) else { return }
            model.devices[i].name = DevicePairing.sanitizeName(name, fallback: model.devices[i].name)
        }
        save()
    }

    public func remove(id: String) {
        lock.withLock { model.devices.removeAll { $0.id == id } }
        save()
    }

    private func save() {
        let snapshot = lock.withLock { model }
        if let url, let data = try? Self.encoder.encode(snapshot) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? data.write(to: url, options: .atomic)) != nil {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        onChange?()
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
