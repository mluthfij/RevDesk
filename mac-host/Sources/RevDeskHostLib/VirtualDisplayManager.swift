import CoreGraphics
import Foundation
import RevDeskCore
import RevDeskVirtualDisplay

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
            resetTurnarounds()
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
    /// panel) until the user picks how to use it. Polls on the main queue until the display has
    /// been in use, extended or mirrored, for `settle` seconds: right after it is created macOS
    /// sometimes reports it in use for about a second before taking it offline to ask.
    /// `onReminder` fires every `reminderInterval` while waiting.
    /// `whileOffline` runs on every poll that finds the display still waiting for a choice.
    public func waitUntilOnline(
        settle: TimeInterval = 2,
        reminderInterval: TimeInterval = 15,
        onReminder: @escaping () -> Void,
        whileOffline: (() -> Void)? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        let poll: TimeInterval = 0.25
        var waited: TimeInterval = 0
        var inUseFor: TimeInterval = 0
        var nextReminder = reminderInterval

        func check() {
            guard displayID != nil else { return completion(false) }
            if arrangement() != .offline {
                if inUseFor >= settle { return completion(true) }
                inUseFor += poll
            } else {
                inUseFor = 0
                whileOffline?()
            }
            waited += poll
            if waited >= nextReminder {
                nextReminder += reminderInterval
                onReminder()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + poll, execute: check)
        }
        check()
    }

    // MARK: - Extend or mirror

    /// Makes the tablet show a copy of the Mac (its built-in display, else its main one) in the
    /// Mac's own mode, without waiting for the user to pick in Control Center. macOS accepts this
    /// "tablet mirrors Mac" while the new display is still offline waiting for a choice (it ignores
    /// the other direction then). Returns whether the tablet now mirrors the Mac.
    @discardableResult
    public func mirrorMac() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let displayID else { return false }
        let others = Self.onlineDisplays().filter { $0 != displayID && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        let main = CGMainDisplayID()
        guard let source = others.first(where: { CGDisplayIsBuiltin($0) != 0 })
            ?? others.first(where: { $0 == main }) ?? others.first
        else { return false }
        if CGDisplayMirrorsDisplay(displayID) == source { return true }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        var result = CGConfigureDisplayMirrorOfDisplay(config, displayID, source)
        if result == .success, let mode = ownMode(of: source) {
            result = CGConfigureDisplayWithDisplayMode(config, source, mode, nil)
        }
        guard result == .success else {
            CGCancelDisplayConfiguration(config)
            Log.warn("Gagal menyiapkan mirror otomatis (CGError \(result.rawValue)).")
            return false
        }
        // For this session only: the display gets a new identity on every start anyway.
        result = CGCompleteDisplayConfiguration(config, .forSession)
        if result != .success {
            Log.warn("Gagal menerapkan mirror otomatis (CGError \(result.rawValue)).")
            return false
        }
        return CGDisplayMirrorsDisplay(displayID) == source
    }

    /// Each Mac display's own mode, noted while it shows its own desktop, so a mirror that shrank
    /// it to the tablet's size can be undone.
    private var ownModes: [CGDirectDisplayID: CGDisplayMode] = [:]
    /// Turnarounds since the tablet joined a mirror, so RevDesk never fights macOS in a loop.
    private var turnarounds = 0
    private var lastTurnaround: Date?
    private var gaveUp = false
    private static let maxTurnarounds = 3
    private static let turnaroundSpacing: TimeInterval = 5
    /// `kDisplayModeDefaultFlag` from IOGraphicsTypes.h: the mode macOS picks for a display by default.
    private static let defaultModeFlag: UInt32 = 0x0000_0004

    /// How the RevDesk display sits among the Mac's displays right now.
    public func arrangement() -> DisplayArrangement {
        guard let displayID else { return .offline }
        let others = Self.onlineDisplays().filter { $0 != displayID }
        // A display that is gone reports 0xFFFFFFFF; only a mirror of a real display counts.
        let tabletMirrors = CGDisplayMirrorsDisplay(displayID)
        // Online without a mode is a moment while macOS sets the display up, not a desktop.
        let tablet = DisplayFacts(
            id: displayID, isOnline: isOnline && CGDisplayCopyDisplayMode(displayID) != nil,
            mirrors: others.contains(tabletMirrors) ? tabletMirrors : 0)
        let facts = others.map {
            DisplayFacts(id: $0, isOnline: true, mirrors: CGDisplayMirrorsDisplay($0), isBuiltin: CGDisplayIsBuiltin($0) != 0)
        }
        return .classify(tablet: tablet, tabletIsMain: CGMainDisplayID() == displayID, others: facts)
    }

    /// The display whose picture goes to the tablet: the Mac display it mirrors, otherwise its own.
    public func captureTarget() -> CGDirectDisplayID? {
        guard let displayID else { return nil }
        return arrangement().captureSource(tablet: displayID)
    }

    /// Notes the mode of every Mac display that shows its own desktop. Call it before `start()` and
    /// while the arrangement is settled; a Mac display that follows the tablet is skipped, since
    /// its mode is the tablet's then.
    public func rememberOwnModes() {
        dispatchPrecondition(condition: .onQueue(.main))
        for id in Self.onlineDisplays() where id != displayID && CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay {
            if let mode = CGDisplayCopyDisplayMode(id) { ownModes[id] = mode }
        }
    }

    /// Keeps every Mac display at its own size. For "share entire screen" macOS mirrors the Mac to
    /// the tablet with the *tablet* as the source, which drops the Mac to the tablet's 1280x800;
    /// this turns that mirror around so the tablet follows the Mac instead. Extend stays as the
    /// user set it, except that on `firstLook` the menu bar goes back to the Mac, as before.
    /// Returns the arrangement as it stands afterwards.
    @discardableResult
    public func reconcile(firstLook: Bool) -> DisplayArrangement {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let displayID else { return .offline }
        let current = arrangement()
        switch current {
        case .offline, .extended: resetTurnarounds()
        case .mirrorOfMac, .macMirrorsTablet: break
        }
        let builtin = Self.onlineDisplays().first { CGDisplayIsBuiltin($0) != 0 }
        switch ArrangementFix.decide(current, builtin: builtin, firstLook: firstLook) {
        case .none:
            return current
        case .moveMenuBarToMac:
            moveMenuBarToMac(tablet: displayID)
        case .makeMacTheSource(let source, let alsoMirror):
            guard turnarounds < Self.maxTurnarounds else {
                if !gaveUp {
                    gaveUp = true
                    Log.warn("macOS terus menjadikan tablet sumber mirror, jadi layar Mac tetap seukuran tablet. "
                        + "Atur sendiri di System Settings → Displays (Optimize for: layar Mac), atau pilih Extend.")
                }
                return current
            }
            if let lastTurnaround, Date().timeIntervalSince(lastTurnaround) < Self.turnaroundSpacing { return current }
            turnarounds += 1
            lastTurnaround = Date()
            makeMacTheSource(source, alsoMirror: alsoMirror, tablet: displayID)
        }
        return arrangement()
    }

    private func resetTurnarounds() {
        turnarounds = 0
        lastTurnaround = nil
        gaveUp = false
    }

    /// One configuration change: `source` shows its own desktop again in its own mode, and the
    /// tablet (plus any other Mac display that followed the tablet) mirrors it.
    private func makeMacTheSource(_ source: CGDirectDisplayID, alsoMirror: [CGDirectDisplayID], tablet: CGDirectDisplayID) {
        let mode = ownMode(of: source)
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        var result = CGConfigureDisplayMirrorOfDisplay(config, source, kCGNullDirectDisplay)
        if result == .success { result = CGConfigureDisplayMirrorOfDisplay(config, tablet, source) }
        for other in alsoMirror where result == .success {
            result = CGConfigureDisplayMirrorOfDisplay(config, other, source)
        }
        if result == .success, let mode { result = CGConfigureDisplayWithDisplayMode(config, source, mode, nil) }
        guard result == .success else {
            CGCancelDisplayConfiguration(config)
            return Log.warn("Gagal menyiapkan mirror dengan Mac sebagai sumber (CGError \(result.rawValue)).")
        }
        result = CGCompleteDisplayConfiguration(config, .permanently)
        if result == .success {
            Log.info("Share entire screen: macOS mengecilkan layar Mac ke ukuran tablet; dibalik agar tablet "
                + "mengikuti layar Mac (\(mode.map(Self.modeText) ?? "mode sekarang")).")
        } else {
            Log.warn("Gagal menjadikan layar Mac sumber mirror (CGError \(result.rawValue)).")
        }
    }

    /// The mode `id` had while showing its own desktop, as it is offered now; macOS' default mode
    /// for the display when none was noted.
    private func ownMode(of id: CGDirectDisplayID) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
        guard let saved = ownModes[id] else {
            return modes.first { $0.ioFlags & Self.defaultModeFlag != 0 && $0.isUsableForDesktopGUI() }
        }
        func sameShape(_ mode: CGDisplayMode) -> Bool {
            mode.width == saved.width && mode.height == saved.height
                && mode.pixelWidth == saved.pixelWidth && mode.pixelHeight == saved.pixelHeight
                && abs(mode.refreshRate - saved.refreshRate) < 0.5
        }
        return modes.first { $0.ioDisplayModeID == saved.ioDisplayModeID && sameShape($0) }
            ?? modes.first(where: sameShape) ?? saved
    }

    /// The display at (0, 0) is the main one (menu bar): keep that on the Mac, with the tablet to
    /// its right.
    private func moveMenuBarToMac(tablet: CGDirectDisplayID) {
        let others = Self.onlineDisplays().filter { $0 != tablet }
        guard let anchor = others.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? others.first else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayOrigin(config, anchor, 0, 0)
        CGConfigureDisplayOrigin(config, tablet, Int32(CGDisplayBounds(anchor).width), 0)
        let result = CGCompleteDisplayConfiguration(config, .permanently)
        if result == .success {
            Log.info("Menu bar dikembalikan ke layar Mac; tablet di sebelah kanannya.")
        } else {
            Log.warn("Gagal memindahkan menu bar ke layar Mac (CGError \(result.rawValue)).")
        }
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private static func modeText(_ mode: CGDisplayMode) -> String {
        String(format: "%dx%d pt, %dx%d px @ %.0f Hz", mode.width, mode.height, mode.pixelWidth, mode.pixelHeight, mode.refreshRate)
    }

    /// Human-readable description of how the display is used and the mode macOS applied.
    public func describe(_ arrangement: DisplayArrangement) -> String {
        guard let displayID else { return "tidak ada layar virtual" }
        let own = CGDisplayCopyDisplayMode(displayID).map(Self.modeText) ?? "mode tidak diketahui"
        switch arrangement {
        case .offline:
            return "belum dipakai (menunggu pilihan Extend atau Share entire screen)"
        case .extended(let isMain):
            let bounds = CGDisplayBounds(displayID)
            return "Extend, \(own), posisi (\(Int(bounds.minX)), \(Int(bounds.minY)))"
                + (isMain ? ", menu bar di tablet" : "")
        case .mirrorOfMac(let source):
            let mac = CGDisplayCopyDisplayMode(source).map(Self.modeText) ?? "mode tidak diketahui"
            return "Mirror, tablet menampilkan salinan layar Mac (\(mac)); ukuran Mac tidak diubah"
        case .macMirrorsTablet:
            return "Mirror dengan tablet sebagai sumber; layar Mac ikut \(own)"
        }
    }

    public func describeCurrentMode() -> String { describe(arrangement()) }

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
