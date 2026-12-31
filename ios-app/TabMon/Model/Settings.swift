import Foundation
import TabMonClientKit

/// How a host is reached when typing an address by hand.
enum ConnectMode: String, Codable, CaseIterable, Identifiable {
    case lan, remote, wss, usb

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lan: return "LAN"
        case .remote: return "VPN"
        case .wss: return "WSS"
        case .usb: return "USB"
        }
    }
}

/// Persisted client preferences, kept in UserDefaults (matching Android's preferences).
struct AppSettings: Codable, Equatable {
    static let fpsOptions: [UInt8] = [15, 30, 60]
    static let bitrateOptionsKbps: [UInt16] = [500, 1_000, 1_500, 2_500, 4_000, 6_000, 8_000, 12_000]

    var touchControl = true
    var trackpadMode = true
    var keyboardEnabled = true
    var keyboardDirect = false
    var swapCtrlCmd = false
    var audio = false
    var microphone = true
    var camera = true
    var clipboard = true
    var remoteAccess = true
    var preferTcp = false
    var zoom = true
    var fps: UInt8 = 60
    var bitrateKbps: UInt16 = 2_500
    var resolutionPreset: DisplayPreset = .auto
    var lastHost = ""
    var lastPort: UInt16 = ProtocolConstants.defaultPort
    var lastMode = ConnectMode.lan

    private static let key = "revdesk.settings"
    private static let legacyKey = "tabmon.settings"

    init() {}

    /// Missing keys keep their defaults so older saved settings still load cleanly.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        touchControl = try c.decodeIfPresent(Bool.self, forKey: .touchControl) ?? d.touchControl
        trackpadMode = try c.decodeIfPresent(Bool.self, forKey: .trackpadMode) ?? d.trackpadMode
        keyboardEnabled = try c.decodeIfPresent(Bool.self, forKey: .keyboardEnabled) ?? d.keyboardEnabled
        keyboardDirect = try c.decodeIfPresent(Bool.self, forKey: .keyboardDirect) ?? d.keyboardDirect
        swapCtrlCmd = try c.decodeIfPresent(Bool.self, forKey: .swapCtrlCmd) ?? d.swapCtrlCmd
        audio = try c.decodeIfPresent(Bool.self, forKey: .audio) ?? d.audio
        microphone = try c.decodeIfPresent(Bool.self, forKey: .microphone) ?? d.microphone
        camera = try c.decodeIfPresent(Bool.self, forKey: .camera) ?? d.camera
        clipboard = try c.decodeIfPresent(Bool.self, forKey: .clipboard) ?? d.clipboard
        remoteAccess = try c.decodeIfPresent(Bool.self, forKey: .remoteAccess) ?? d.remoteAccess
        preferTcp = try c.decodeIfPresent(Bool.self, forKey: .preferTcp) ?? d.preferTcp
        zoom = try c.decodeIfPresent(Bool.self, forKey: .zoom) ?? d.zoom
        fps = try c.decodeIfPresent(UInt8.self, forKey: .fps) ?? d.fps
        if !Self.fpsOptions.contains(fps) { fps = d.fps }
        bitrateKbps = try c.decodeIfPresent(UInt16.self, forKey: .bitrateKbps) ?? d.bitrateKbps
        if !Self.bitrateOptionsKbps.contains(bitrateKbps) { bitrateKbps = d.bitrateKbps }
        resolutionPreset = (try? c.decodeIfPresent(DisplayPreset.self, forKey: .resolutionPreset)) ?? d.resolutionPreset
        lastHost = try c.decodeIfPresent(String.self, forKey: .lastHost) ?? d.lastHost
        lastPort = try c.decodeIfPresent(UInt16.self, forKey: .lastPort) ?? d.lastPort
        lastMode = (try? c.decodeIfPresent(ConnectMode.self, forKey: .lastMode)) ?? d.lastMode
    }

    static func load() -> AppSettings {
        let defaults = UserDefaults.standard
        let data = defaults.data(forKey: key) ?? defaults.data(forKey: legacyKey)
        guard let data, let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    static func formatBitrate(_ kbps: UInt16) -> String {
        kbps < 1_000 ? "\(kbps) kbps" : String(format: "%.1f Mbps", Double(kbps) / 1_000.0)
    }
}
