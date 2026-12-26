import AppKit
import ApplicationServices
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

    /// Called on `queue` when a tablet left-click focuses an editable text field on macOS.
    var onTextInputFocused: (() -> Void)?

    /// Shows macOS' own prompt pointing at Privacy & Security → Accessibility (once per app).
    public static func requestPermission() { _ = CGRequestPostEventAccess() }

    private let queue = DispatchQueue(label: "tabmon.input", qos: .userInteractive)
    private let source: CGEventSource?
    private let videoSize: CGSize

    // Queue state.
    private var mode = Mode.off
    private var displayID: CGDirectDisplayID?
    /// The display the frame shows, in global points; absolute touches stay on it.
    private var targetDisplay = CGRect.zero
    private var pressed: PointerButton?
    private var pressedClicks = 1
    private var lastPoint = CGPoint.zero
    private var hasLastPoint = false
    private var lastMoveRelAt: Double = -Double.infinity
    private var clicks = ClickCounter()
    private var scrollRemainder = (dx: 0.0, dy: 0.0)
    private var scrollTotal = (dx: 0.0, dy: 0.0)
    private var inGesture = false
    private var inMomentum = false
    private var movesWhilePressed = 0
    /// A three-finger swipe that follows the fingers is under way.
    private var trackedSwipe: (axis: SwipeAxis, progress: Double)?
    /// Physical keys the tablet pressed and has not released yet (kVK codes), released if it leaves.
    private var heldKeys = Set<UInt16>()
    /// Buttons of the tablet's physical mouse held on macOS (raw relative mode).
    private var rawButtons: MouseButtons = []
    private var rawClicks = 1
    private var rawCursor = CGPoint.zero
    private var rawCursorAt: Double = -Double.infinity
    private var rawMoves = 0

    init(videoSize: CGSize) {
        self.videoSize = videoSize
        source = CGEventSource(stateID: .hidSystemState)
        // By default macOS ignores the Mac's own mouse and trackpad for 0.25 s after every posted
        // event; with a finger dragging that would lock the trackpad out entirely.
        source?.localEventsSuppressionInterval = 0
        // Every event built from this source carries the marker, which is how LocalInputLock tells
        // the tablet's input from the Mac's own keyboard and trackpad.
        source?.userData = LocalInputLock.eventMarker
    }

    func setMode(_ newMode: Mode) {
        queue.async {
            guard newMode != self.mode else { return }
            self.finishOpenGestures()
            self.releaseHeldKeys()
            self.releaseRawButtons()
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

    func handle(_ track: InputSwipeTrackPayload) {
        queue.async { self.swipeTrack(track) }
    }

    func handle(_ moveRel: InputMoveRelPayload) {
        queue.async { self.moveRelative(moveRel) }
    }

    func handle(_ text: InputTextPayload) {
        queue.async { self.typeText(text) }
    }

    func handle(_ key: InputKeyPayload) {
        queue.async { self.pressSpecialKey(key.key) }
    }

    func handle(_ key: InputHardwareKeyPayload) {
        queue.async { self.hardwareKey(key) }
    }

    func handle(_ mouse: InputMouseRelPayload) {
        queue.async { self.rawMouse(mouse) }
    }

    /// The tablet left: never leave a mouse button held or a scroll gesture open.
    func reset() {
        queue.async {
            self.finishOpenGestures()
            self.releaseHeldKeys()
            self.releaseRawButtons()
        }
    }

    // MARK: - Pointer

    private func pointer(_ p: InputPointerPayload) {
        guard mode != .off, let bounds = targetBounds() else { return }
        let atCursor = p.action == .downHere || p.action == .upHere || p.action == .downDragHere
        let point: CGPoint
        if p.action == .upHere, pressed != nil, hasLastPoint {
            // Drop at the exact point our drag ended so WindowServer lag never snaps items back.
            point = lastPoint
        } else if atCursor {
            point = currentCursor(fallbackBounds: bounds, preferLast: p.action == .downDragHere)
        } else {
            point = absolutePoint(x: p.x, y: p.y, in: bounds)
        }
        let previous = hasLastPoint ? lastPoint : point
        lastPoint = point
        hasLastPoint = true
        switch p.action {
        case .move:
            let dx = point.x - previous.x
            let dy = point.y - previous.y
            if let held = pressed {
                movesWhilePressed += 1
                mouse(held == .left ? .leftMouseDragged : .rightMouseDragged, at: point, dx: dx, dy: dy,
                      button: held, clicks: pressedClicks)
            } else {
                mouse(.mouseMoved, at: point, dx: dx, dy: dy, button: .left)
            }
        case .down, .downHere, .downDragHere:
            finishOpenGestures()
            if !atCursor { mouse(.mouseMoved, at: point, button: .left) }  // arrive first for absolute touch
            if p.action == .downDragHere {
                // Keep clickState at 1 so Finder/title bars start a clean drag instead of opening/zooming.
                clicks.reset()
                pressedClicks = 1
            } else {
                pressedClicks = clicks.press(
                    p.button, at: point, now: ProcessInfo.processInfo.systemUptime, interval: NSEvent.doubleClickInterval)
            }
            pressed = p.button
            movesWhilePressed = 0
            mouse(p.button == .left ? .leftMouseDown : .rightMouseDown, at: point, button: p.button, clicks: pressedClicks,
                  log: "tekan \(name(p.button))\(p.action == .downDragHere ? " (drag)" : pressedClicks > 1 ? " (klik ke-\(pressedClicks))" : "") di \(describe(point))")
        case .up, .upHere:
            guard let held = pressed else { return }
            let wasClick = held == .left && movesWhilePressed == 0
            pressed = nil
            mouse(held == .left ? .leftMouseUp : .rightMouseUp, at: point, button: held, clicks: pressedClicks,
                  log: "lepas \(name(held)) di \(describe(point))\(movesWhilePressed > 0 ? " setelah \(movesWhilePressed) gerakan (drag)" : "")")
            if wasClick, mode == .post {
                scheduleTextFocusCheck()
            }
        }
    }

    private func moveRelative(_ m: InputMoveRelPayload) {
        guard mode != .off, let bounds = targetBounds() else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Advance monotonically from lastPoint during drags and rapid bursts; only re-read
        // WindowServer after an idle pause so queued async posts never overwrite each other.
        let preferLast = pressed != nil || (now - lastMoveRelAt < 0.15)
        let current = currentCursor(fallbackBounds: bounds, preferLast: preferLast)
        let allowed = mode == .dryRun ? [bounds] : Self.onlineDisplayBounds(fallback: bounds)
        let next = InputMapping.relativePoint(from: current, dx: m.dx, dy: m.dy, in: bounds.size, displayBounds: allowed)
        let dx = next.x - current.x
        let dy = next.y - current.y
        lastPoint = next
        hasLastPoint = true
        lastMoveRelAt = now
        if let held = pressed {
            movesWhilePressed += 1
            mouse(held == .left ? .leftMouseDragged : .rightMouseDragged, at: next, dx: dx, dy: dy,
                  button: held, clicks: pressedClicks)
        } else {
            mouse(.mouseMoved, at: next, dx: dx, dy: dy, button: .left)
        }
    }

    private func mouse(
        _ type: CGEventType, at point: CGPoint, dx: Double = 0, dy: Double = 0,
        button: PointerButton, clicks: Int = 0, log: String? = nil
    ) {
        guard let event = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
            mouseButton: button == .left ? .left : .right)
        else { return }
        if dx != 0 || dy != 0 {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        }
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
            let point = absolutePoint(x: s.x, y: s.y, in: bounds)
            lastPoint = point
            mouse(.mouseMoved, at: point, button: .left)
            scrollRemainder = (0, 0)
            scrollTotal = (0, 0)
            inGesture = true
        case .beganAtCursor:
            finishOpenGestures()
            let recentMove = ProcessInfo.processInfo.systemUptime - lastMoveRelAt < 0.15
            lastPoint = currentCursor(fallbackBounds: bounds, preferLast: recentMove)
            hasLastPoint = true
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
        let point = absolutePoint(x: s.x, y: s.y, in: bounds)
        lastPoint = point
        let shortcut = InputMapping.swipeShortcut(for: s.direction)
        // Focus the display under the fingers so Mission Control / Spaces acts on it.
        if mode == .post { mouse(.mouseMoved, at: point, button: .left) }
        postControlArrow(keyCode: CGKeyCode(shortcut.keyCode), label: "swipe 3 jari → \(shortcut.label) di \(describe(point))")
    }

    /// A swipe streamed as it moves: Spaces / Mission Control follow the fingers through dock
    /// swipe events, the way the Mac's trackpad drives them.
    private func swipeTrack(_ t: InputSwipeTrackPayload) {
        guard mode != .off, let bounds = targetBounds() else { return }
        let progress = SwipeTracking.progress(axis: t.axis, travel: t.travel)
        let axisName = t.axis == .horizontal ? "Space" : "Mission Control"
        switch t.phase {
        case .began:
            finishOpenGestures()
            // Spaces and Mission Control act on the display under the pointer: bring it there first.
            let point = absolutePoint(x: t.x, y: t.y, in: bounds)
            lastPoint = point
            hasLastPoint = true
            if mode == .post { mouse(.mouseMoved, at: point, button: .left) }
            trackedSwipe = (t.axis, progress)
            postDockSwipe(t.axis, .began, progress: progress, speed: 0,
                          log: "swipe 3 jari mulai (\(axisName)) di \(describe(point))")
        case .changed:
            guard let open = trackedSwipe, open.axis == t.axis else { return }
            trackedSwipe = (t.axis, progress)
            postDockSwipe(t.axis, .changed, progress: progress, speed: 0, log: nil)
        case .ended, .cancelled:
            guard let open = trackedSwipe, open.axis == t.axis else { return }
            trackedSwipe = nil
            let speed = SwipeTracking.speed(axis: t.axis, velocity: t.velocity)
            let complete = t.phase == .ended && SwipeTracking.shouldComplete(progress: progress, speed: speed)
            let outcome = complete ? "jadi" : "batal"
            postDockSwipe(t.axis, complete ? .ended : .cancelled, progress: progress, speed: speed,
                          log: String(format: "swipe 3 jari selesai (%@): progress %.2f, %.2f layar/detik → %@",
                                      axisName, progress, speed, outcome))
        }
    }

    private func postDockSwipe(_ axis: SwipeAxis, _ phase: DockSwipeEvents.Phase, progress: Double, speed: Double, log: String?) {
        let dock = DockSwipeEvents.shared
        guard dock.isAvailable else {
            // No dock swipes on this macOS: the old shortcut, once, when a swipe completes.
            if phase == .ended {
                let direction = SwipeTracking.direction(axis: axis, progress: progress)
                let shortcut = InputMapping.swipeShortcut(for: direction)
                postControlArrow(keyCode: CGKeyCode(shortcut.keyCode), label: "swipe 3 jari → \(shortcut.label)")
            } else if mode == .dryRun, let log {
                Log.info("Sentuhan (uji, tidak dikirim ke macOS): \(log)")
            }
            return
        }
        let motion: DockSwipeEvents.Motion = axis == .horizontal ? .horizontal : .vertical
        switch mode {
        case .post:
            // Posted where the probe and Mac Mouse Fix post them; the HID tap gains nothing here.
            dock.event(motion: motion, phase: phase, progress: progress, velocity: speed, source: source)?
                .post(tap: .cgSessionEventTap)
        case .dryRun:
            if let log { Log.info("Sentuhan (uji, tidak dikirim ke macOS): \(log)") }
        case .off:
            break
        }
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

    // MARK: - Keyboard (virtual keyboard bar)

    private func typeText(_ payload: InputTextPayload) {
        guard mode != .off else { return }
        if mode == .dryRun {
            // Privacy: never log typed text contents, only length.
            Log.info("Sentuhan (uji, tidak dikirim ke macOS): ketik \(payload.text.utf8.count) byte\(payload.submitEnter ? " + Return" : "")")
            return
        }
        let segments = InputMapping.splitTextSegments(payload.text)
        for segment in segments {
            switch segment {
            case .text(let chunk):
                let utf16 = Array(chunk.utf16)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                else { continue }
                utf16.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                    up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            case .returnKey:
                postKey(code: SpecialKey.returnKey.macKeyCode)
            }
            usleep(2_000)
        }
        if payload.submitEnter { postKey(code: SpecialKey.returnKey.macKeyCode) }
    }

    // MARK: - Physical mouse, raw relative (Bluetooth / USB mouse grabbed on the tablet)

    /// Moves the one macOS cursor by the mouse's counts from wherever it is now, so the Mac's own
    /// trackpad and the tablet's mouse steer the same cursor across every display.
    private func rawMouse(_ m: InputMouseRelPayload) {
        guard mode != .off, let bounds = targetBounds() else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Within a burst, continue from our own last point: WindowServer lags behind queued posts.
        // After a pause, re-read the cursor: the Mac's trackpad may have moved it meanwhile.
        let current: CGPoint
        if now - rawCursorAt < 0.1 || mode == .dryRun && rawCursorAt > -Double.infinity {
            current = rawCursor
        } else if mode == .post, let location = CGEvent(source: nil)?.location {
            current = location
        } else {
            current = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        var point = current
        if m.dx != 0 || m.dy != 0 {
            let delta = MouseAcceleration.points(dx: m.dx, dy: m.dy, scaling: Self.mouseScaling)
            let allowed = mode == .dryRun ? [bounds] : Self.onlineDisplayBounds(fallback: bounds)
            point = InputMapping.clamp(CGPoint(x: current.x + delta.dx, y: current.y + delta.dy), to: allowed)
            let type: CGEventType = rawButtons.contains(.left) ? .leftMouseDragged
                : rawButtons.contains(.right) ? .rightMouseDragged
                : rawButtons.isEmpty ? .mouseMoved : .otherMouseDragged
            postRawMouse(type, at: point, dx: delta.dx, dy: delta.dy, button: MouseButtons.all.first(where: { rawButtons.contains($0) }) ?? .left)
            rawMoves += 1
            if mode == .dryRun, rawMoves % 30 == 0 {
                Log.info("Sentuhan (uji, tidak dikirim ke macOS): mouse fisik di \(describe(point))")
            }
        }
        rawCursor = point
        rawCursorAt = now
        lastPoint = point
        hasLastPoint = true

        let pressed = m.buttons.subtracting(rawButtons)
        let released = rawButtons.subtracting(m.buttons)
        for button in MouseButtons.all where released.contains(button) {
            rawButtons.remove(button)
            postRawButton(button, down: false, at: point)
        }
        for button in MouseButtons.all where pressed.contains(button) {
            rawButtons.insert(button)
            postRawButton(button, down: true, at: point)
        }
        if m.wheelV != 0 || m.wheelH != 0 { postRawWheel(m, at: point) }
    }

    private func postRawButton(_ button: MouseButtons, down: Bool, at point: CGPoint) {
        let type: CGEventType
        switch button {
        case .left: type = down ? .leftMouseDown : .leftMouseUp
        case .right: type = down ? .rightMouseDown : .rightMouseUp
        default: type = down ? .otherMouseDown : .otherMouseUp
        }
        if down {
            if button == .left || button == .right {
                rawClicks = clicks.press(button == .left ? .left : .right, at: point,
                                         now: ProcessInfo.processInfo.systemUptime, interval: NSEvent.doubleClickInterval)
            } else {
                rawClicks = 1
            }
        }
        let label = Self.rawButtonName(button)
        postRawMouse(type, at: point, button: button, clicks: rawClicks,
                     log: "mouse fisik \(down ? "tekan" : "lepas") \(label)\(down && rawClicks > 1 ? " (klik ke-\(rawClicks))" : "") di \(describe(point))")
    }

    private func postRawMouse(
        _ type: CGEventType, at point: CGPoint, dx: Double = 0, dy: Double = 0,
        button: MouseButtons, clicks: Int = 0, log: String? = nil
    ) {
        let cgButton: CGMouseButton = button == .left ? .left : button == .right ? .right : .center
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton)
        else { return }
        if button == .back || button == .forward {
            // Buttons 4 and 5: browsers and Finder read them as Back / Forward.
            event.setIntegerValueField(.mouseEventButtonNumber, value: button == .back ? 3 : 4)
        }
        if dx != 0 || dy != 0 {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        }
        if clicks > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        deliver(event, log: log)
    }

    private func postRawWheel(_ m: InputMouseRelPayload, at point: CGPoint) {
        let lines = MouseAcceleration.wheelLines(wheelV: m.wheelV, wheelH: m.wheelH, natural: Self.naturalScrolling)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                  wheel1: lines.v, wheel2: lines.h, wheel3: 0)
        else { return }
        event.location = point
        deliver(event, log: "roda mouse fisik \(m.wheelV) / \(m.wheelH) takik di \(describe(point))")
    }

    private func releaseRawButtons() {
        let held = rawButtons
        rawButtons = []
        for button in MouseButtons.all where held.contains(button) {
            postRawButton(button, down: false, at: rawCursorAt > -Double.infinity ? rawCursor : lastPoint)
        }
        rawCursorAt = -Double.infinity
    }

    private static func rawButtonName(_ b: MouseButtons) -> String {
        switch b {
        case .left: return "kiri"
        case .right: return "kanan"
        case .middle: return "tengah"
        case .back: return "Back"
        default: return "Forward"
        }
    }

    /// "Tracking speed" for mice from System Settings, read once.
    private static let mouseScaling: Double = {
        let value = UserDefaults.standard.object(forKey: "com.apple.mouse.scaling") as? Double
        return value ?? MouseAcceleration.defaultScaling
    }()

    /// System Settings → Mouse → Natural scrolling (shared with the trackpad), read on each notch.
    private static var naturalScrolling: Bool {
        CFPreferencesCopyAppValue("com.apple.swipescrolldirection" as CFString, kCFPreferencesAnyApplication) as? Bool ?? true
    }

    // MARK: - Physical keyboard (Bluetooth / USB keyboard on the tablet)

    private func hardwareKey(_ key: InputHardwareKeyPayload) {
        guard mode != .off else { return }
        if key.down { heldKeys.insert(key.keyCode) } else { heldKeys.remove(key.keyCode) }
        if mode == .dryRun {
            // Privacy: never log which character was typed, only keys that type nothing.
            guard !key.isRepeat else { return }
            let name = key.isCharacterKey ? "karakter" : "kode \(key.keyCode)"
            Log.info("Sentuhan (uji, tidak dikirim ke macOS): keyboard fisik \(key.down ? "tekan" : "lepas") \(name)\(Self.describe(key.modifiers))")
            return
        }
        postHardwareKey(key)
    }

    private func postHardwareKey(_ key: InputHardwareKeyPayload) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key.keyCode), keyDown: key.down)
        else { return }
        var flags = Self.flags(key.modifiers)
        if InputHardwareKeyPayload.arrowKeyCodes.contains(key.keyCode) { flags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
        if InputHardwareKeyPayload.functionFlagKeyCodes.contains(key.keyCode) { flags.insert(.maskSecondaryFn) }
        if key.isModifierKey {
            // A real keyboard reports Shift / Command / … as flagsChanged with the new modifier state.
            event.type = .flagsChanged
        }
        event.flags = flags
        if key.isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.post(tap: .cghidEventTap)
    }

    /// The tablet left mid-press: lift every key it still holds so nothing sticks on the Mac.
    private func releaseHeldKeys() {
        let held = heldKeys
        heldKeys.removeAll()
        guard mode == .post else { return }
        for code in held {
            postHardwareKey(InputHardwareKeyPayload(down: false, keyCode: code))
        }
    }

    private static func flags(_ m: HardwareKeyModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if m.contains(.shift) { flags.insert(.maskShift) }
        if m.contains(.control) { flags.insert(.maskControl) }
        if m.contains(.option) { flags.insert(.maskAlternate) }
        if m.contains(.command) { flags.insert(.maskCommand) }
        if m.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        if m.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }

    private static func describe(_ m: HardwareKeyModifiers) -> String {
        var names: [String] = []
        if m.contains(.control) { names.append("⌃") }
        if m.contains(.option) { names.append("⌥") }
        if m.contains(.shift) { names.append("⇧") }
        if m.contains(.command) { names.append("⌘") }
        if m.contains(.capsLock) { names.append("⇪") }
        if m.contains(.function) { names.append("fn") }
        return names.isEmpty ? "" : " dengan " + names.joined()
    }

    private func pressSpecialKey(_ key: SpecialKey) {
        guard mode != .off else { return }
        if mode == .dryRun {
            Log.info("Sentuhan (uji, tidak dikirim ke macOS): tombol \(key.label)")
            return
        }
        postKey(code: key.macKeyCode)
    }

    private func postKey(code: UInt16) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false)
        else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// Wait briefly after a click so Safari/Chrome/Finder update focus before inspecting AX role.
    /// Reads metadata only (role/subrole/enabled/editable ancestor); never reads field values.
    private func scheduleTextFocusCheck() {
        queue.asyncAfter(deadline: .now() + .milliseconds(90)) { [weak self] in
            guard let self, self.mode == .post, Self.isFocusedElementEditable() else { return }
            self.onTextInputFocused?()
        }
    }

    private static func isFocusedElementEditable() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef
        else { return false }
        let element = ref as! AXUIElement

        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String

        var subroleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
        let subrole = subroleRef as? String

        var enabledRef: CFTypeRef?
        var enabled = true
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledRef) == .success,
           let flag = enabledRef as? Bool {
            enabled = flag
        }

        var ancestorRef: CFTypeRef?
        let hasEditableAncestor = AXUIElementCopyAttributeValue(element, "AXEditableAncestor" as CFString, &ancestorRef) == .success
            && ancestorRef != nil

        return InputMapping.isEditableAccessibilityElement(
            role: role, subrole: subrole, enabled: enabled, hasEditableAncestor: hasEditableAncestor)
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
        if let open = trackedSwipe {
            // Never leave a Space half way across: snap it back.
            trackedSwipe = nil
            postDockSwipe(open.axis, .cancelled, progress: open.progress, speed: 0, log: "swipe 3 jari dibatalkan")
        }
    }

    private func deliver(_ event: CGEvent, log: String?) {
        switch mode {
        case .post: event.post(tap: .cghidEventTap)
        case .dryRun: if let log { Log.info("Sentuhan (uji, tidak dikirim ke macOS): \(log)") }
        case .off: break
        }
    }

    /// The area in global points that the whole video frame stands for: the virtual display's,
    /// or, when it mirrors a Mac display, that display's widened by the bars around its fitted
    /// picture. Notes the display itself in `targetDisplay`. In dry-run mode, the frame itself.
    private func targetBounds() -> CGRect? {
        if mode == .dryRun {
            targetDisplay = CGRect(origin: .zero, size: videoSize)
            return targetDisplay
        }
        guard var id = displayID else { return nil }
        let mirrored = CGDisplayMirrorsDisplay(id)
        if mirrored != kCGNullDirectDisplay { id = mirrored }
        let bounds = CGDisplayBounds(id)
        guard !bounds.isEmpty else { return nil }
        targetDisplay = bounds
        return AspectFit.canvasArea(display: bounds, canvas: videoSize)
    }

    /// Where a touch at an absolute tablet position lands: what the tablet shows there, and the
    /// nearest edge of the display for a touch on the bars beside a mirrored Mac picture.
    private func absolutePoint(x: UInt16, y: UInt16, in bounds: CGRect) -> CGPoint {
        InputMapping.clamp(InputMapping.point(x: x, y: y, in: bounds), to: [targetDisplay])
    }

    private func currentCursor(fallbackBounds: CGRect, preferLast: Bool) -> CGPoint {
        if preferLast && hasLastPoint { return lastPoint }
        if mode == .post, let location = CGEvent(source: nil)?.location { return location }
        if !hasLastPoint && !fallbackBounds.isEmpty {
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
