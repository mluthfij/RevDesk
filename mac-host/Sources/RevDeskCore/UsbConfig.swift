import Foundation

/// Parsed device entry from `adb devices -l`.
public struct AdbDevice: Equatable, Sendable {
    public let serial: String
    public let state: String
    public let model: String?

    public init(serial: String, state: String, model: String? = nil) {
        self.serial = serial
        self.state = state
        self.model = model
    }

    public var isPreferredRevDesk: Bool {
        guard let model else { return false }
        let normalized = model.uppercased().replacingOccurrences(of: "-", with: "_")
        return normalized.contains("SM_T285")
    }
}

/// Pure parsers for `adb devices -l` and `adb reverse --list` used by `UsbBridgeManager` and tests.
public enum UsbConfig {
    public enum Selection: Equatable, Sendable {
        case waiting
        case selected(AdbDevice)
        case unauthorized(AdbDevice)
        case multiple([AdbDevice])
        case serialNotFound(String)
    }

    public static func parseAdbDevices(_ output: String) -> [AdbDevice] {
        var result: [AdbDevice] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }
            let model = parts.dropFirst(2)
                .first(where: { $0.hasPrefix("model:") })
                .map { String($0.dropFirst("model:".count)) }
            result.append(AdbDevice(serial: parts[0], state: parts[1], model: model))
        }
        return result
    }

    public static func selectDevice(from devices: [AdbDevice], preferredSerial: String?) -> Selection {
        if let preferredSerial = preferredSerial?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferredSerial.isEmpty {
            guard let match = devices.first(where: { $0.serial == preferredSerial }) else {
                return .serialNotFound(preferredSerial)
            }
            if match.state == "device" { return .selected(match) }
            if match.state == "unauthorized" { return .unauthorized(match) }
            return .waiting
        }

        let online = devices.filter { $0.state == "device" }
        if online.count == 1 {
            return .selected(online[0])
        }
        if online.count > 1 {
            let preferred = online.filter(\.isPreferredRevDesk)
            if preferred.count == 1 {
                return .selected(preferred[0])
            }
            return .multiple(online)
        }
        if let unauth = devices.first(where: { $0.state == "unauthorized" }) {
            return .unauthorized(unauth)
        }
        return .waiting
    }

    public static func hasReverseMapping(_ output: String, port: UInt16) -> Bool {
        let target = "tcp:\(port)"
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 3 else { continue }
            if parts[1] == target && parts[2] == target {
                return true
            }
        }
        return false
    }
}
