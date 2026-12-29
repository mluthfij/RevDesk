import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import RevDeskCore

/// Locks the Mac's own keyboard, trackpad and mouse while the tablet keeps driving the Mac.
///
/// An active CGEventTap at the HID level sees every input event before any app. Events that
/// `InputInjector` posts carry `eventMarker` in their source user data and pass; everything from the
/// Mac's own hardware is filtered by `LocalLockFilter` (dropped, or Ctrl+C / five clicks unlock).
///
/// Safety: the lock lives only in this process' memory. It is never saved, so a crash, a quit or a
/// reboot always gives the Mac its input back. While locked, a watchdog re-enables the tap if macOS
/// disables it, and unlocks if that fails or Accessibility is revoked, so the tablet never shows
/// "locked" while the Mac is not. The tap runs on its own thread so a busy main thread cannot stall
/// the Mac's input.
///
/// `engage`, `release` and `onChange` belong to the main queue.
public final class LocalInputLock: @unchecked Sendable {
    /// "TMLK". Set on InputInjector's event source; macOS copies it into every event it creates.
    public static let eventMarker: Int64 = 0x544D_4C4B

    public struct Stats: Equatable, Sendable {
        public var keys = 0
        public var pointer = 0
        public var scroll = 0
        public var gestures = 0
        public var system = 0
        public var other = 0
        public var fromTablet = 0

        public var dropped: Int { keys + pointer + scroll + gestures + system + other }
    }

    /// An active event tap needs Accessibility (the same right RevDesk uses to post the tablet's touches).
    public static var isPermitted: Bool { AXIsProcessTrusted() }

    /// Main queue: every state change, with why it changed.
    public var onChange: ((InputLockState, InputLockReason) -> Void)?
    /// Main queue.
    public private(set) var state: InputLockState = .unlocked
    /// Main queue: no event tap, only the state machine (`--test-pattern`).
    public private(set) var isSimulated = false

    // Guarded by `stateLock`: read by the tap thread.
    private let stateLock = NSLock()
    private var engaged = false
    private var filter = LocalLockFilter()
    private var stats = Stats()
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?

    // Main queue.
    private var watchdog: DispatchSourceTimer?
    private var reenableFailures = 0
    private var engagedAt: Double = 0
    private var tapLevel = ""

    public init() {}

    /// Locks the Mac's input. Returns false, and stays unlocked, if macOS refuses the event tap.
    @discardableResult
    public func engage(simulated: Bool = false) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !state.isLocked else { return true }
        isSimulated = simulated
        engagedAt = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        filter = LocalLockFilter(heldKeys: simulated ? [] : Self.heldKeys(), heldButtons: simulated ? [] : Self.heldButtons())
        stats = Stats()
        engaged = true
        stateLock.unlock()

        if simulated {
            Log.info("Mac lock (test mode): no event tap. The Mac keyboard and trackpad remain unlocked.")
        } else {
            guard startTap() else {
                stateLock.lock()
                engaged = false
                stateLock.unlock()
                Log.warn("Could not lock the Mac because macOS rejected the event tap. Make sure RevDesk (or Terminal) is allowed in "
                    + "System Settings → Privacy & Security → Accessibility.")
                return false
            }
            startWatchdog()
            Log.info("Mac is locked (\(tapLevel)): keyboard, trackpad and Mac mouse are blocked; the tablet can still control. "
                + "Unlock with Ctrl+C on the Mac keyboard, five quick trackpad clicks, or the tablet lock button.")
        }
        state = .locked
        if !simulated, IsSecureEventInputEnabled() { state = .lockedKeyboardOpen }
        onChange?(state, .tablet)
        if state == .lockedKeyboardOpen { logSecureInput() }
        return true
    }

    /// Unlocks. `note` replaces the reason in the log line (e.g. "tablet disconnected").
    public func release(_ reason: InputLockReason, note: String? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard state.isLocked else { return }
        stopTap()
        watchdog?.cancel()
        watchdog = nil
        stateLock.lock()
        let summary = stats
        stateLock.unlock()
        let seconds = Int(ProcessInfo.processInfo.systemUptime - engagedAt)
        // Counts only: what was typed is never looked at beyond the unlock shortcut.
        Log.info("Mac unlocked (\(note ?? Self.describe(reason))) after \(seconds) seconds. Blocked: \(summary.keys) keystrokes, "
            + "\(summary.pointer) gerakan/klik, \(summary.scroll) scroll, \(summary.gestures) gestur, \(summary.system) tombol media.")
        state = .unlocked
        isSimulated = false
        onChange?(.unlocked, reason)
    }

    /// Main queue.
    public var currentStats: Stats {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stats
    }

    public static func describe(_ reason: InputLockReason) -> String {
        switch reason {
        case .none: return "No reason."
        case .tablet: return "from the tablet"
        case .macShortcut: return "Ctrl+C on the Mac keyboard"
        case .macClicks: return "5 quick clicks on Mac trackpad"
        case .menuBar: return "from the RevDesk menu bar"
        case .tapFailed: return "macOS disabled the event tap or Accessibility permission was revoked"
        case .inputUnavailable: return "The touch tablet no longer controls the Mac."
        case .timeLimit: return "test time limit"
        }
    }

    // MARK: - Event tap (own thread)

    private func startTap() -> Bool {
        let ready = DispatchSemaphore(value: 0)
        var created = false
        let thread = Thread { [self] in
            let mask = CGEventMask.max
            let info = Unmanaged.passUnretained(self).toOpaque()
            var level = "HID"
            var port = CGEvent.tapCreate(
                tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: localInputLockCallback, userInfo: info)
            if port == nil {
                // Session level still blocks keys, clicks and scrolls; the cursor itself may still move.
                level = "session"
                port = CGEvent.tapCreate(
                    tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                    eventsOfInterest: mask, callback: localInputLockCallback, userInfo: info)
            }
            guard let port, let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
                ready.signal()
                return
            }
            let loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            stateLock.lock()
            tap = port
            runLoop = loop
            stateLock.unlock()
            tapLevel = level == "HID" ? "event tap HID" : "session tap event, cursor may still be moving"
            created = true
            ready.signal()
            CFRunLoopRun()
            CFRunLoopRemoveSource(loop, source, .commonModes)
            CFMachPortInvalidate(port)
        }
        thread.name = "revdesk.input-lock"
        thread.qualityOfService = .userInteractive
        thread.start()
        guard ready.wait(timeout: .now() + 2) == .success else { return false }
        return created
    }

    private func stopTap() {
        stateLock.lock()
        engaged = false
        let port = tap
        let loop = runLoop
        tap = nil
        runLoop = nil
        stateLock.unlock()
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let loop { CFRunLoopStop(loop) }
    }

    /// Tap thread. Returning nil drops the event.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stateLock.lock()
            let port = engaged ? tap : nil
            stateLock.unlock()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let fromTablet = event.getIntegerValueField(.eventSourceUserData) == Self.eventMarker
        let raw = type.rawValue
        var subtype: Int?
        if raw == LocalLockFilter.EventType.systemDefined, !fromTablet {
            subtype = NSEvent(cgEvent: event).map { Int($0.subtype.rawValue) }
        }

        stateLock.lock()
        guard engaged else {
            stateLock.unlock()
            return Unmanaged.passUnretained(event)
        }
        let decision = filter.decide(
            type: raw, fromTablet: fromTablet,
            keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
            flags: event.flags.rawValue,
            mouseButton: Int(event.getIntegerValueField(.mouseEventButtonNumber)),
            systemSubtype: subtype,
            timestamp: ProcessInfo.processInfo.systemUptime)
        switch decision {
        case .pass:
            if fromTablet { stats.fromTablet += 1 }
        case .drop:
            count(raw)
        case .unlock:
            // Stop filtering at once; the main queue tears the tap down.
            engaged = false
        }
        stateLock.unlock()

        switch decision {
        case .pass:
            return Unmanaged.passUnretained(event)
        case .drop:
            return nil
        case .unlock(let reason):
            DispatchQueue.main.async { self.release(reason) }
            return nil  // the C key / fifth click itself reaches no app
        }
    }

    /// Under `stateLock`.
    private func count(_ type: UInt32) {
        switch LocalLockFilter.category(of: type) {
        case .key: stats.keys += 1
        case .pointer: stats.pointer += 1
        case .scroll: stats.scroll += 1
        case .gesture: stats.gestures += 1
        case .system: stats.system += 1
        case .other: stats.other += 1
        }
    }

    // MARK: - Watchdog (main queue)

    private func startWatchdog() {
        reenableFailures = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.checkHealth() }
        timer.resume()
        watchdog = timer
    }

    private func checkHealth() {
        guard state.isLocked, !isSimulated else { return }
        guard Self.isPermitted else {
            release(.tapFailed, note: "Accessibility permission revoked")
            return
        }
        stateLock.lock()
        let port = tap
        stateLock.unlock()
        guard let port else {
            release(.tapFailed)
            return
        }
        if !CGEvent.tapIsEnabled(tap: port) {
            CGEvent.tapEnable(tap: port, enable: true)
            if CGEvent.tapIsEnabled(tap: port) {
                Log.warn("macOS briefly disabled the Mac lock event tap. The event tap was reenabled.")
                reenableFailures = 0
            } else {
                reenableFailures += 1
                if reenableFailures >= 2 {
                    release(.tapFailed)
                    return
                }
            }
        }
        let next: InputLockState = IsSecureEventInputEnabled() ? .lockedKeyboardOpen : .locked
        if next != state {
            state = next
            onChange?(next, .none)
            if next == .lockedKeyboardOpen {
                logSecureInput()
            } else {
                Log.info("Secure Input ended. The Mac keyboard is locked again.")
            }
        }
    }

    private func logSecureInput() {
        Log.warn("macOS Secure Input is active (password field or Secure Keyboard Entry). The Mac keyboard is unlocked, and "
            + "Ctrl+C cannot unlock the Mac. The trackpad stays locked. Unlock with five quick clicks or from the tablet.")
    }

    // MARK: - Held keys at lock time

    private static func heldKeys() -> Set<UInt16> {
        Set((0..<128).map { UInt16($0) }.filter { CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0)) })
    }

    private static func heldButtons() -> Set<Int> {
        Set((0..<5).filter { button in
            guard let mouseButton = CGMouseButton(rawValue: UInt32(button)) else { return false }
            return CGEventSource.buttonState(.hidSystemState, button: mouseButton)
        })
    }
}

private func localInputLockCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<LocalInputLock>.fromOpaque(userInfo).takeUnretainedValue().handle(type: type, event: event)
}
