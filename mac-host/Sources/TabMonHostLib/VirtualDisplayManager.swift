import CoreGraphics
import Foundation
import TabMonVirtualDisplay

public enum VirtualDisplayError: Error, LocalizedError {
    case unavailable(detail: String)
    case creationFailed(detail: String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let detail):
            return "CGVirtualDisplay tidak tersedia di macOS ini (\(detail)). API privat ini mungkin berubah; perbarui VirtualDisplayManager."
        case .creationFailed(let detail):
            return "Gagal membuat layar virtual: \(detail)"
        }
    }
}

/// Owns one extended display backed by the private `CGVirtualDisplay` API.
/// All calls must happen on the main queue (the display's termination handler fires there too).
public final class VirtualDisplayManager {
    public let name: String
    public let width: Int
    public let height: Int
    public let refreshRate: Double
    public let hiDPI: Bool

    /// Called on the main queue if macOS tears the display down by itself.
    public var onTerminated: (() -> Void)?

    public private(set) var displayID: CGDirectDisplayID?
    private var display: TMVirtualDisplay?

    /// Physical size of the SM-T285 panel (7", 16:10). Only informs macOS' DPI bookkeeping.
    private static let sizeInMillimeters = CGSize(width: 151, height: 94)
    /// Stable identity so macOS remembers where the user placed the display in Arrangement.
    private static let vendorID: UInt32 = 0x1A2B
    private static let productID: UInt32 = 0x0285
    private static let serialNumber: UInt32 = 1

    public init(name: String, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) {
        self.name = name
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
    }

    deinit { display?.invalidate() }

    public var isRunning: Bool { display != nil }

    @discardableResult
    public func start() throws -> CGDirectDisplayID {
        dispatchPrecondition(condition: .onQueue(.main))
        if let displayID { return displayID }
        do {
            let created = try TMVirtualDisplay(
                name: name,
                width: UInt32(width),
                height: UInt32(height),
                refreshRate: refreshRate,
                hiDPI: hiDPI,
                sizeInMillimeters: Self.sizeInMillimeters,
                vendorID: Self.vendorID,
                productID: Self.productID,
                serialNumber: Self.serialNumber,
                terminationHandler: { [weak self] in self?.handleTermination() })
            display = created
            displayID = created.displayID
            if hiDPI { selectHiDPIMode(created.displayID) }
            return created.displayID
        } catch let error as TMVirtualDisplayError {
            if error.code == .unavailable {
                throw VirtualDisplayError.unavailable(detail: error.localizedDescription)
            }
            throw VirtualDisplayError.creationFailed(detail: error.localizedDescription)
        }
    }

    public func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        display?.invalidate()
        display = nil
        displayID = nil
    }

    public var isOnline: Bool {
        guard let displayID else { return false }
        return CGDisplayIsOnline(displayID) != 0
    }

    /// macOS 27 keeps every new display "offline" (Control Center shows its screen-mirroring
    /// panel) until the user picks how to use it. Polls on the main queue until CoreGraphics
    /// reports the display online; `onReminder` fires every `reminderInterval` while waiting.
    public func waitUntilOnline(
        reminderInterval: TimeInterval = 15,
        onReminder: @escaping () -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        let poll: TimeInterval = 0.25
        var waited: TimeInterval = 0
        var nextReminder = reminderInterval

        func check() {
            guard displayID != nil else { return completion(false) }
            if isOnline { return completion(true) }
            waited += poll
            if waited >= nextReminder {
                nextReminder += reminderInterval
                onReminder()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + poll, execute: check)
        }
        check()
    }

    /// The tablet is meant to *extend* the desktop. If macOS mirrored it (or made it the main
    /// display), undo that and place it to the right of the other display. Returns true when a
    /// change was applied. A normal extended arrangement chosen by the user is left untouched.
    @discardableResult
    public func ensureExtended() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let displayID, isOnline else { return false }
        let others = Self.onlineDisplays().filter { $0 != displayID }
        guard let anchor = others.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? others.first else { return false }

        let mirrored = CGDisplayIsInMirrorSet(displayID) != 0
            || CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay
            || others.contains { CGDisplayMirrorsDisplay($0) == displayID }
        let isMain = CGMainDisplayID() == displayID
        guard mirrored || isMain else { return false }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay)
        for other in others where CGDisplayMirrorsDisplay(other) == displayID {
            CGConfigureDisplayMirrorOfDisplay(config, other, kCGNullDirectDisplay)
        }
        // The display at (0, 0) is the main one (menu bar): keep that on the Mac.
        let anchorBounds = CGDisplayBounds(anchor)
        CGConfigureDisplayOrigin(config, anchor, 0, 0)
        CGConfigureDisplayOrigin(config, displayID, Int32(anchorBounds.width), 0)
        let result = CGCompleteDisplayConfiguration(config, .permanently)
        if result != .success { Log.warn("Gagal mengubah layar ke mode extend (CGError \(result.rawValue)).") }
        return result == .success
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Human-readable description of the mode macOS actually applied.
    public func describeCurrentMode() -> String {
        guard let displayID, let mode = CGDisplayCopyDisplayMode(displayID) else { return "mode tidak diketahui" }
        let bounds = CGDisplayBounds(displayID)
        return String(
            format: "%dx%d pt, %dx%d px @ %.0f Hz, posisi (%.0f, %.0f)",
            mode.width, mode.height, mode.pixelWidth, mode.pixelHeight, mode.refreshRate,
            bounds.origin.x, bounds.origin.y)
    }

    /// With hiDPI enabled macOS offers a "looks like w/2 × h/2" Retina variant of our pixel mode;
    /// switch to it so text is rendered at 2x and stays sharp on the 7" panel.
    private func selectHiDPIMode(_ displayID: CGDirectDisplayID) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              let retina = modes.first(where: {
                  $0.pixelWidth == width && $0.pixelHeight == height && $0.width * 2 == width && $0.isUsableForDesktopGUI()
              })
        else {
            Log.warn("Mode HiDPI \(width / 2)x\(height / 2) tidak ditawarkan macOS; tetap memakai 1x.")
            return
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayWithDisplayMode(config, displayID, retina, nil)
        if CGCompleteDisplayConfiguration(config, .forSession) != .success {
            Log.warn("Gagal mengaktifkan mode HiDPI; tetap memakai 1x.")
        }
    }

    private func handleTermination() {
        Log.warn("macOS menghentikan layar virtual.")
        display = nil
        displayID = nil
        onTerminated?()
    }
}
