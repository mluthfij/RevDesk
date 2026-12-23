import AppKit
import CoreGraphics
import Foundation
import TabMonCore

/// Posts the tablet's touch commands as macOS mouse and scroll events on the virtual display.
///
/// macOS only lets an app post events when it holds the "post events" right, which System
/// Settings lists under Privacy & Security → Accessibility for the app that launched tabmon-host
/// (Terminal, iTerm, …). Commands run in arrival order on a private serial queue; every entry
/// point is thread-safe.
public final class InputInjector: @unchecked Sendable {
    enum Mode {
        /// Drop everything (no tablet, no permission, or --no-input).
        case off
        /// Post to macOS.
        case post
        /// --test-pattern: there is no display to touch, so gestures are only logged.
        case dryRun
    }

    public static var isPermitted: Bool { CGPreflightPostEventAccess() }

    /// Shows macOS' own prompt pointing at Privacy & Security → Accessibility (once per app).
    public static func requestPermission() { _ = CGRequestPostEventAccess() }

    private let queue = DispatchQueue(label: "tabmon.input", qos: .userInteractive)
    private let source: CGEventSource?
    private let videoSize: CGSize

    // Queue state.
    private var mode = Mode.off
    private var displayID: CGDirectDisplayID?
    private var pressed: PointerButton?
    private var pressedClicks = 1
    private var lastPoint = CGPoint.zero
    private var clicks = ClickCounter()
    private var scrollRemainder = (dx: 0.0, dy: 0.0)
    private var scrollTotal = (dx: 0.0, dy: 0.0)
    private var inGesture = false
    private var inMomentum = false
    private var movesWhilePressed = 0

    init(videoSize: CGSize) {
        self.videoSize = videoSize
        source = CGEventSource(stateID: .hidSystemState)
        // By default macOS ignores the Mac's own mouse and trackpad for 0.25 s after every posted
        // event; with a finger dragging that would lock the trackpad out entirely.
        source?.localEventsSuppressionInterval = 0
    }

    func setMode(_ newMode: Mode) {
        queue.async {
            guard newMode != self.mode else { return }
            self.finishOpenGestures()
            self.mode = newMode
        }
    }

    func setDisplay(_ id: CGDirectDisplayID?) {
        queue.async { self.displayID = id }
    }

    func handle(_ pointer: InputPointerPayload) {
        queue.async { self.pointer(pointer) }
    }

    func handle(_ scroll: InputScrollPayload) {
        queue.async { self.scroll(scroll) }
    }

    func handle(_ swipe: InputSwipePayload) {
        queue.async { self.swipe(swipe) }
    }

    func handle(_ moveRel: InputMoveRelPayload) {
        queue.async { self.moveRelative(moveRel) }
    }

    /// The tablet left: never leave a mouse button held or a scroll gesture open.
    func reset() {
        queue.async { self.finishOpenGestures() }
    }

    // MARK: - Pointer

    private func pointer(_ p: InputPointerPayload) {
        guard mode != .off, let bounds = targetBounds() else { return }
        let atCursor = p.action == .downHere || p.action == .upHere
        let point = atCursor ? currentCursor(fallbackBounds: bounds) : InputMapping.point(x: p.x, y: p.y, in: bounds)
        lastPoint = point
        switch p.action {
        case .move:
            if let held = pressed {
                movesWhilePressed += 1
                mouse(held == .left ? .leftMouseDragged : .rightMouseDragged, at: point, button: held, clicks: pressedClicks)
            } else {
                mouse(.mouseMoved, at: point, button: .left)
            }
        case .down, .downHere:
            finishOpenGestures()
            if !atCursor { mouse(.mouseMoved, at: point, button: .left) }  // arrive first for absolute touch
            pressedClicks = clicks.press(
                p.button, at: point, now: ProcessInfo.processInfo.systemUptime, interval: NSEvent.doubleClickInterval)
            pressed = p.button
            movesWhilePressed = 0
            mouse(p.button == .left ? .leftMouseDown : .rightMouseDown, at: point, button: p.button, clicks: pressedClicks,
                  log: "tekan \(name(p.button))\(pressedClicks > 1 ? " (klik ke-\(pressedClicks))" : "") di \(describe(point))")
        case .up, .upHere:
            guard let held = pressed else { return }
            pressed = nil
            mouse(held == .left ? .leftMouseUp : .rightMouseUp, at: point, button: held, clicks: pressedClicks,
                  log: "lepas \(name(held)) di \(describe(point))\(movesWhilePressed > 0 ? " setelah \(movesWhilePressed) gerakan (drag)" : "")")
        }
    }

    private func moveRelative(_ m: InputMoveRelPayload) {
        guard mode != .off, let bounds = targetBounds() else { return }
        let current = currentCursor(fallbackBounds: bounds)
        let allowed = mode == .dryRun ? [bounds] : Self.onlineDisplayBounds(fallback: bounds)
        let next = InputMapping.relativePoint(from: current, dx: m.dx, dy: m.dy, in: bounds.size, displayBounds: allowed)
        lastPoint = next
        if let held = pressed {
            movesWhilePressed += 1
            mouse(held == .left ? .leftMouseDragged : .rightMouseDragged, at: next, button: held, clicks: pressedClicks)
        } else {
            mouse(.mouseMoved, at: next, button: .left)
        }
    }

    private func mouse(_ type: CGEventType, at point: CGPoint, button: PointerButton, clicks: Int = 0, log: String? = nil) {
        guard let event = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
            mouseButton: button == .left ? .left : .right)
        else { return }
        if clicks > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        deliver(event, log: log)
    }

    // MARK: - Scroll

    private func scroll(_ s: InputScrollPayload) {
        guard mode != .off, let bounds = targetBounds() else { return }
        switch s.phase {
        case .began:
            finishOpenGestures()
            // The window under the fingers is the one that scrolls.
            let point = InputMapping.point(x: s.x, y: s.y, in: bounds)
            lastPoint = point
            mouse(.mouseMoved, at: point, button: .left)
            scrollRemainder = (0, 0)
            scrollTotal = (0, 0)
            inGesture = true
        case .beganAtCursor:
            finishOpenGestures()
            lastPoint = currentCursor(fallbackBounds: bounds)
            scrollRemainder = (0, 0)
            scrollTotal = (0, 0)
            inGesture = true
        case .momentumBegan:
            if inGesture { postScroll(dx: 0, dy: 0, phase: .ended) }
            inGesture = false
            inMomentum = true
        case .changed, .ended:
            guard inGesture else { return }  // a stray update without its start
        case .momentum, .momentumEnded:
            guard inMomentum else { return }
        }

        let distance = InputMapping.distance(dx: s.dx, dy: s.dy, in: bounds.size)
        let x = distance.dx + scrollRemainder.dx
        let y = distance.dy + scrollRemainder.dy
        let wheelX = Int32(x.rounded(.towardZero))
        let wheelY = Int32(y.rounded(.towardZero))
        scrollRemainder = (x - Double(wheelX), y - Double(wheelY))
        scrollTotal = (scrollTotal.dx + distance.dx, scrollTotal.dy + distance.dy)
        postScroll(dx: wheelX, dy: wheelY, phase: s.phase)

        if s.phase == .ended { inGesture = false }
        if s.phase == .momentumEnded { inMomentum = false }
    }

    /// Positive values move the content right / down, with the fingers: what a touchscreen does
    /// whatever the Mac's "natural scrolling" setting (that setting only flips real devices).
    private func postScroll(dx: Int32, dy: Int32, phase: ScrollPhase) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
        else { return }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        var scrollPhase: CGScrollPhase?
        var momentumPhase = CGMomentumScrollPhase.none
        switch phase {
        case .began, .beganAtCursor: scrollPhase = .began
        case .changed: scrollPhase = .changed
        case .ended: scrollPhase = .ended
        case .momentumBegan: momentumPhase = .begin
        case .momentum: momentumPhase = .continuous
        case .momentumEnded: momentumPhase = .end
        }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(scrollPhase?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase.rawValue))
        var log: String?
        switch phase {
        case .began, .beganAtCursor: log = "scroll dua jari mulai di \(describe(lastPoint))"
        case .ended: log = String(format: "scroll selesai: geser %.0f, %.0f pt", scrollTotal.dx, scrollTotal.dy)
        case .momentumEnded: log = String(format: "momentum selesai: total %.0f, %.0f pt", scrollTotal.dx, scrollTotal.dy)
        default: break
        }
        deliver(event, log: log)
    }

    // MARK: - Swipe (Mission Control / App Exposé / Spaces)

    private static let controlKeyCode: CGKeyCode = 59

    private func swipe(_ s: InputSwipePayload) {
        guard mode != .off, s.fingers == 3, let bounds = targetBounds() else { return }
        finishOpenGestures()
        let point = InputMapping.point(x: s.x, y: s.y, in: bounds)
        lastPoint = point
        let shortcut = InputMapping.swipeShortcut(for: s.direction)
        // Focus the display under the fingers so Mission Control / Spaces acts on it.
        if mode == .post { mouse(.mouseMoved, at: point, button: .left) }
        postControlArrow(keyCode: CGKeyCode(shortcut.keyCode), label: "swipe 3 jari → \(shortcut.label) di \(describe(point))")
    }

    /// WindowServer honors Ctrl+Arrow from a HID source when Control is pressed as its own event.
    private func postControlArrow(keyCode: CGKeyCode, label: String) {
        let arrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]
        guard let ctrlDown = CGEvent(keyboardEventSource: source, virtualKey: Self.controlKeyCode, keyDown: true),
              let arrowDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let arrowUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false),
              let ctrlUp = CGEvent(keyboardEventSource: source, virtualKey: Self.controlKeyCode, keyDown: false)
        else { return }
        ctrlDown.flags = .maskControl
        arrowDown.flags = arrowFlags
        arrowUp.flags = arrowFlags
        ctrlUp.flags = []
        deliver(ctrlDown, log: label)
        deliver(arrowDown, log: nil)
        deliver(arrowUp, log: nil)
        deliver(ctrlUp, log: nil)
    }

    // MARK: - Helpers

    private func finishOpenGestures() {
        if let held = pressed {
            pressed = nil
            mouse(held == .left ? .leftMouseUp : .rightMouseUp, at: lastPoint, button: held, clicks: pressedClicks)
        }
        if inGesture {
            inGesture = false
            postScroll(dx: 0, dy: 0, phase: .ended)
        }
        if inMomentum {
            inMomentum = false
            postScroll(dx: 0, dy: 0, phase: .momentumEnded)
        }
    }

    private func deliver(_ event: CGEvent, log: String?) {
        switch mode {
        case .post: event.post(tap: .cghidEventTap)
        case .dryRun: if let log { Log.info("Sentuhan (uji, tidak dikirim ke macOS): \(log)") }
        case .off: break
        }
    }

    /// The virtual display's area in global points; when macOS mirrors onto it, the mirrored
    /// display's. In dry-run mode, the video frame itself.
    private func targetBounds() -> CGRect? {
        if mode == .dryRun { return CGRect(origin: .zero, size: videoSize) }
        guard var id = displayID else { return nil }
        let mirrored = CGDisplayMirrorsDisplay(id)
        if mirrored != kCGNullDirectDisplay { id = mirrored }
        let bounds = CGDisplayBounds(id)
        return bounds.isEmpty ? nil : bounds
    }

    private func currentCursor(fallbackBounds: CGRect) -> CGPoint {
        if mode == .post, let location = CGEvent(source: nil)?.location { return location }
        if lastPoint == .zero && !fallbackBounds.isEmpty {
            return CGPoint(x: fallbackBounds.midX, y: fallbackBounds.midY)
        }
        return lastPoint
    }

    private static func onlineDisplayBounds(fallback: CGRect) -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [fallback] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [fallback] }
        let rects = ids.prefix(Int(count)).map { CGDisplayBounds($0) }.filter { !$0.isEmpty }
        return rects.isEmpty ? [fallback] : rects
    }

    private func name(_ button: PointerButton) -> String { button == .left ? "kiri" : "kanan" }

    private func describe(_ point: CGPoint) -> String { String(format: "(%.0f, %.0f)", point.x, point.y) }
}
