import AppKit
import Foundation
import RevDeskCore

/// The colours of iTerm2's default profile, so the tablet's terminals look like iTerm2 on the Mac.
enum ITermTheme {
    private static let domain = "com.googlecode.iterm2" as CFString

    /// iTerm2's default profile as it is now, in the Mac's current appearance; nil without iTerm2.
    static func current() -> TerminalTheme? {
        guard let profiles = CFPreferencesCopyAppValue("New Bookmarks" as CFString, domain) as? [[String: Any]],
              !profiles.isEmpty else { return nil }
        let guid = CFPreferencesCopyAppValue("Default Bookmark Guid" as CFString, domain) as? String
        // A default kept elsewhere (a dynamic profile) is not in the list: the first profile then.
        let profile = profiles.first { $0["Guid"] as? String == guid } ?? profiles[0]
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String
        return theme(from: profile, dark: style == "Dark")
    }

    /// The profile's colours. A profile with separate light and dark colours gives those of `dark`,
    /// as iTerm2 does in that appearance. nil if it has none.
    static func theme(from profile: [String: Any], dark: Bool) -> TerminalTheme? {
        let separate = profile["Use Separate Colors for Light and Dark Mode"] as? Bool ?? false
        let suffix = dark ? " (Dark)" : " (Light)"
        var names = ["foreground": "Foreground Color", "background": "Background Color", "cursor": "Cursor Color"]
        for i in 0..<16 { names["color\(i)"] = "Ansi \(i) Color" }
        var colors: [String: String] = [:]
        for (name, key) in names {
            let value = (separate ? profile[key + suffix] : nil) ?? profile[key]
            if let hex = hex(value) { colors[name] = hex }
        }
        return colors.isEmpty ? nil : TerminalTheme(colors: colors)
    }

    /// An iTerm2 colour (`Red/Green/Blue Component` in its `Color Space`) as sRGB `#RRGGBB`.
    static func hex(_ value: Any?) -> String? {
        guard let dict = value as? [String: Any],
              let red = (dict["Red Component"] as? NSNumber)?.doubleValue,
              let green = (dict["Green Component"] as? NSNumber)?.doubleValue,
              let blue = (dict["Blue Component"] as? NSNumber)?.doubleValue else { return nil }
        let color: NSColor
        switch dict["Color Space"] as? String {
        case "sRGB": color = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        case "P3": color = NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
        default: color = NSColor(calibratedRed: red, green: green, blue: blue, alpha: 1) // older profiles
        }
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ c: CGFloat) -> Int { Int((min(max(c, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(srgb.redComponent), byte(srgb.greenComponent), byte(srgb.blueComponent))
    }
}
