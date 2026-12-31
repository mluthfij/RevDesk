import GameController
import SwiftUI
import TabMonClientKit
import UIKit

/// The host's screen and every way to control it from iPhone/iPad:
/// - fingers and Apple Pencil through `TouchGestures` (matching Android);
/// - trackpad/mouse: hidden iPad pointer, position/clicks/scroll forwarded to host;
/// - hardware keyboard: key by key (`inputHardwareKey`) with optional Ctrl/Cmd swap, or text fallback;
/// - local pinch-to-zoom + HUD zoom steps + soft-keyboard vertical pan in Touch mode.
final class VideoViewController: UIViewController, TouchGestureSink, UIPointerInteractionDelegate {
    let model: SessionModel
    private let videoView = UIView()
    private var gestures: TouchGestures!
    private var activeTouches: [UITouch] = []
    private var touchIds: [ObjectIdentifier: Int] = [:]
    private var nextTouchId = 0
    private var deadlineTimer: Timer?
    private var displayLink: CADisplayLink?
    private var pointerTouch: UITouch?
    private var pointerButton: PointerButton = .left
    private var hoverPoint: CGPoint?
    private var scrollLast = CGPoint.zero
    private var heldKeys: [UIKeyboardHIDUsage: Timer] = [:]
    private let haptics = UIImpactFeedbackGenerator(style: .medium)
    private var zoom: CGFloat = 1
    private var pan = CGPoint.zero
    private var kbdPanY: CGFloat = 0
    private var keyboardTop: CGFloat = 0
    private var lastTouchY: CGFloat = 0

    init(model: SessionModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .black
        root.isMultipleTouchEnabled = true
        root.clipsToBounds = true
        videoView.isUserInteractionEnabled = false
        videoView.layer.addSublayer(model.renderer.layer)
        root.addSubview(videoView)
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        gestures = TouchGestures(sink: self)
        view.addInteraction(UIPointerInteraction(delegate: self))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        view.addGestureRecognizer(hover)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        view.addGestureRecognizer(scroll)

        model.onZoomStep = { [weak self] delta in self?.stepZoom(delta) }
        model.onZoomReset = { [weak self] in self?.resetZoom() }

        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardChanged(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardHidden(_:)),
            name: UIResponder.keyboardWillHideNotification, object: nil
        )
        applySettings()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        deadlineTimer?.invalidate()
        displayLink?.invalidate()
        heldKeys.values.forEach { $0.invalidate() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override var canBecomeFirstResponder: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersPointerLocked: Bool { false }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutVideo()
    }

    func applySettings() {
        gestures?.setMode(model.settings.trackpadMode ? .trackpad : .touch)
        gestures?.setZoomEnabled(model.settings.zoom)
        gestures?.setSwipeTracking(model.hostFeatures.contains(.swipeTracking))
        if !model.settings.zoom && zoom != 1 { resetZoom() }
        if !model.keyboardBarVisible && kbdPanY != 0 {
            kbdPanY = 0
            applyZoom()
        }
        layoutVideo()
    }

    /// Keeps the host's aspect ratio; touches are measured in `videoView`'s local bounds.
    private func layoutVideo() {
        let bounds = view.bounds
        let size = model.videoSize
        guard size.width > 0, size.height > 0, bounds.width > 0 else { return }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        videoView.transform = .identity
        videoView.frame = CGRect(x: (bounds.width - fitted.width) / 2, y: (bounds.height - fitted.height) / 2,
                                 width: fitted.width, height: fitted.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model.renderer.layer.frame = videoView.bounds
        CATransaction.commit()
        applyZoom()
        gestures?.setViewSize(width: fitted.width, height: fitted.height)
    }

    private var touchesDriveMac: Bool { model.touchDrivesMac }

    // MARK: Soft keyboard pan (Touch mode)

    @objc private func keyboardChanged(_ note: Notification) {
        guard model.keyboardBarVisible, !model.settings.trackpadMode, touchesDriveMac,
              let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let local = view.convert(endFrame, from: nil)
        keyboardTop = max(0, local.minY - 88)
        let limit = Double(max(0, view.bounds.height - keyboardTop))
        let target = CGFloat(KeyboardPan.target(
            tapY: Double(lastTouchY > 0 ? lastTouchY : view.bounds.midY),
            keyboardTop: Double(keyboardTop),
            margin: 24,
            currentPan: Double(kbdPanY),
            limit: limit
        ))
        UIView.animate(withDuration: 0.2) {
            self.kbdPanY = target
            self.applyZoom()
        }
    }

    @objc private func keyboardHidden(_ note: Notification) {
        keyboardTop = 0
        guard kbdPanY != 0 else { return }
        UIView.animate(withDuration: 0.2) {
            self.kbdPanY = 0
            self.applyZoom()
        }
    }

    // MARK: Touches

    private func id(for touch: UITouch) -> Int {
        let key = ObjectIdentifier(touch)
        if let id = touchIds[key] { return id }
        nextTouchId += 1
        touchIds[key] = nextTouchId
        return nextTouchId
    }

    private func snapshot() -> ([Int], [Double], [Double]) {
        var ids: [Int] = [], xs: [Double] = [], ys: [Double] = []
        for touch in activeTouches {
            let p = touch.location(in: videoView)
            ids.append(id(for: touch))
            xs.append(Double(p.x))
            ys.append(Double(p.y))
        }
        return (ids, xs, ys)
    }

    private static func ms(_ event: UIEvent?) -> Int64 { Int64((event?.timestamp ?? CACurrentMediaTime()) * 1_000) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            if touch.type == .indirectPointer {
                pointerBegan(touch, event: event)
                continue
            }
            lastTouchY = touch.location(in: view).y
            activeTouches.append(touch)
            let (ids, xs, ys) = snapshot()
            let action: TouchGestures.Action = activeTouches.count == 1 ? .down : .pointerDown
            gestures.onTouch(action, index: activeTouches.count - 1, ids: ids, xs: xs, ys: ys, time: Self.ms(event))
        }
        afterTouch()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let pointer = pointerTouch, touches.contains(pointer) { pointerMoved(pointer) }
        guard touches.contains(where: { $0.type != .indirectPointer }) else { return }
        let (ids, xs, ys) = snapshot()
        gestures.onTouch(.move, index: 0, ids: ids, xs: xs, ys: ys, time: Self.ms(event))
        afterTouch()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            if touch === pointerTouch {
                pointerEnded(touch)
                continue
            }
            guard let index = activeTouches.firstIndex(where: { $0 === touch }) else { continue }
            let (ids, xs, ys) = snapshot()
            let action: TouchGestures.Action = activeTouches.count == 1 ? .up : .pointerUp
            gestures.onTouch(action, index: index, ids: ids, xs: xs, ys: ys, time: Self.ms(event))
            activeTouches.remove(at: index)
            touchIds[ObjectIdentifier(touch)] = nil
        }
        afterTouch()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let pointer = pointerTouch, touches.contains(pointer) { pointerEnded(pointer) }
        gestures.onTouch(.cancel, index: 0, ids: [0], xs: [0], ys: [0], time: Self.ms(event))
        activeTouches.removeAll { touches.contains($0) }
        if activeTouches.isEmpty { touchIds.removeAll() }
        afterTouch()
    }

    private func afterTouch() {
        deadlineTimer?.invalidate()
        if let deadline = gestures.nextDeadline {
            let delay = max(0, Double(deadline) / 1_000 - CACurrentMediaTime())
            deadlineTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.gestures.onDeadline(now: Int64(CACurrentMediaTime() * 1_000)) }
            }
        }
        if gestures.isAnimating && displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    @objc private func frame(_ link: CADisplayLink) {
        gestures.onFrame(now: Int64(link.timestamp * 1_000))
        if !gestures.isAnimating {
            link.invalidate()
            displayLink = nil
        }
    }

    // MARK: TouchGestureSink

    func pointer(_ action: PointerAction, button: PointerButton, x: UInt16, y: UInt16) {
        guard touchesDriveMac else { return }
        model.client.sendPointer(InputPointerPayload(action: action, button: button, x: x, y: y))
    }

    func moveRel(dx: Int16, dy: Int16) {
        guard touchesDriveMac else { return }
        model.client.sendMoveRel(InputMoveRelPayload(dx: dx, dy: dy))
    }

    func scroll(_ phase: RevDeskCore.ScrollPhase, dx: Int16, dy: Int16, x: UInt16, y: UInt16) {
        guard touchesDriveMac else { return }
        model.client.sendScroll(InputScrollPayload(phase: phase, dx: dx, dy: dy, x: x, y: y))
    }

    func swipe(fingers: UInt8, direction: SwipeDirection, x: UInt16, y: UInt16) {
        guard touchesDriveMac else { return }
        model.client.sendSwipe(InputSwipePayload(fingers: fingers, direction: direction, x: x, y: y))
    }

    func swipeTrack(_ phase: SwipeTrackPhase, axis: SwipeAxis, travel: Int32, velocity: Int32, x: UInt16, y: UInt16) {
        guard touchesDriveMac, model.hostFeatures.contains(.swipeTracking) else { return }
        model.client.sendSwipeTrack(InputSwipeTrackPayload(phase: phase, axis: axis, travel: travel, velocity: velocity, x: x, y: y))
    }

    func toggleHud() { model.hudVisible.toggle() }

    func longPressed() {
        if touchesDriveMac { haptics.impactOccurred() }
    }

    func dragStarted() {
        if touchesDriveMac { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }

    func pinchZoom(scale: Double, focusX: Double, focusY: Double, panDx: Double, panDy: Double) {
        let newZoom = max(1, min(4, zoom * CGFloat(scale)))
        let size = videoView.bounds.size
        let q = CGPoint(x: CGFloat(focusX) - size.width / 2, y: CGFloat(focusY) - size.height / 2)
        pan.x += (zoom - newZoom) * q.x + CGFloat(panDx) * newZoom
        pan.y += (zoom - newZoom) * q.y + CGFloat(panDy) * newZoom
        zoom = newZoom
        applyZoom()
    }

    func pinchZoomEnd() {
        if zoom < 1.05 { resetZoom() }
    }

    func stepZoom(_ delta: CGFloat) {
        let next = max(1, min(4, zoom + delta))
        if next < 1.05 {
            resetZoom()
            return
        }
        zoom = next
        applyZoom()
    }

    func resetZoom() {
        zoom = 1
        pan = .zero
        applyZoom()
    }

    private func applyZoom() {
        let size = videoView.bounds.size
        let limitX = max(0, (size.width * zoom - view.bounds.width) / 2)
        let limitY = max(0, (size.height * zoom - view.bounds.height) / 2)
        pan.x = max(-limitX, min(limitX, pan.x))
        pan.y = max(-limitY, min(limitY, pan.y))
        videoView.transform = CGAffineTransform(translationX: pan.x, y: pan.y + kbdPanY).scaledBy(x: zoom, y: zoom)
        if abs(model.zoomScale - zoom) > 0.01 {
            model.zoomScale = zoom
        }
    }

    // MARK: Trackpad and mouse

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        touchesDriveMac ? .hidden() : nil
    }

    private func wire(_ point: CGPoint) -> (UInt16, UInt16) {
        let size = videoView.bounds.size
        return (TouchGestures.toInputPosition(Double(point.x), size: Double(size.width)),
                TouchGestures.toInputPosition(Double(point.y), size: Double(size.height)))
    }

    @objc private func hovered(_ hover: UIHoverGestureRecognizer) {
        guard touchesDriveMac, pointerTouch == nil else { return }
        let p = hover.location(in: videoView)
        hoverPoint = p
        guard hover.state == .began || hover.state == .changed else { return }
        let (x, y) = wire(p)
        model.client.sendPointer(InputPointerPayload(action: .move, button: .left, x: x, y: y))
    }

    private func pointerBegan(_ touch: UITouch, event: UIEvent?) {
        guard touchesDriveMac else { return }
        pointerTouch = touch
        pointerButton = event?.buttonMask.contains(.secondary) == true ? .right : .left
        let (x, y) = wire(touch.location(in: videoView))
        model.client.sendPointer(InputPointerPayload(action: .down, button: pointerButton, x: x, y: y))
    }

    private func pointerMoved(_ touch: UITouch) {
        let (x, y) = wire(touch.location(in: videoView))
        model.client.sendPointer(InputPointerPayload(action: .move, button: pointerButton, x: x, y: y))
    }

    private func pointerEnded(_ touch: UITouch) {
        let (x, y) = wire(touch.location(in: videoView))
        model.client.sendPointer(InputPointerPayload(action: .up, button: pointerButton, x: x, y: y))
        pointerTouch = nil
    }

    @objc private func scrolled(_ pan: UIPanGestureRecognizer) {
        guard touchesDriveMac else { return }
        let size = videoView.bounds.size
        let t = pan.translation(in: videoView)
        let (x, y) = wire(hoverPoint ?? pan.location(in: videoView))
        func units(_ v: CGFloat, _ full: CGFloat) -> Int16 { Int16(clamping: Int((v / max(1, full) * 65_535).rounded())) }
        switch pan.state {
        case .began:
            scrollLast = t
            model.client.sendScroll(InputScrollPayload(phase: .began, dx: 0, dy: 0, x: x, y: y))
        case .changed:
            let dx = units(t.x - scrollLast.x, size.width), dy = units(t.y - scrollLast.y, size.height)
            scrollLast = t
            if dx != 0 || dy != 0 { model.client.sendScroll(InputScrollPayload(phase: .changed, dx: dx, dy: dy, x: x, y: y)) }
        default:
            model.client.sendScroll(InputScrollPayload(phase: .ended, dx: 0, dy: 0, x: x, y: y))
        }
    }

    // MARK: Hardware keyboard

    private func mappedKeyCode(for usage: UIKeyboardHIDUsage) -> UInt16? {
        guard let code = HidKeyMap.macKeyCode(hidUsage: usage.rawValue) else { return nil }
        if model.settings.swapCtrlCmd {
            switch code {
            case 0x3B: return 0x37  // L Ctrl -> L Cmd
            case 0x37: return 0x3B  // L Cmd -> L Ctrl
            case 0x3E: return 0x36  // R Ctrl -> R Cmd
            case 0x36: return 0x3E  // R Cmd -> R Ctrl
            default: break
            }
        }
        return code
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key, touchesDriveMac else { unhandled.insert(press); continue }
            if model.hostTakesHardwareKeys, let code = mappedKeyCode(for: key.keyCode) {
                sendKey(code, down: true, repeat: false, flags: key.modifierFlags)
                startRepeat(key, code: code)
            } else if !sendAsText(key) {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        endPresses(presses)
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        endPresses(presses)
        super.pressesCancelled(presses, with: event)
    }

    private func endPresses(_ presses: Set<UIPress>) {
        for press in presses {
            guard let key = press.key else { continue }
            heldKeys.removeValue(forKey: key.keyCode)?.invalidate()
            guard touchesDriveMac, model.hostTakesHardwareKeys,
                  let code = mappedKeyCode(for: key.keyCode) else { continue }
            sendKey(code, down: false, repeat: false, flags: key.modifierFlags)
        }
    }

    private func sendKey(_ code: UInt16, down: Bool, repeat isRepeat: Bool, flags: UIKeyModifierFlags) {
        var modifiers: HardwareKeyModifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if model.settings.swapCtrlCmd {
            if flags.contains(.command) { modifiers.insert(.control) }
            if flags.contains(.control) { modifiers.insert(.command) }
        } else {
            if flags.contains(.control) { modifiers.insert(.control) }
            if flags.contains(.command) { modifiers.insert(.command) }
        }
        if flags.contains(.alternate) { modifiers.insert(.option) }
        if flags.contains(.alphaShift) { modifiers.insert(.capsLock) }
        model.client.sendHardwareKey(InputHardwareKeyPayload(down: down, isRepeat: isRepeat, keyCode: code, modifiers: modifiers))
    }

    private func startRepeat(_ key: UIKey, code: UInt16) {
        guard !InputHardwareKeyPayload.modifierKeyCodes.contains(code) else { return }
        heldKeys[key.keyCode]?.invalidate()
        let flags = key.modifierFlags
        let usage = key.keyCode
        heldKeys[usage] = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.heldKeys[usage] != nil else { return }
                self.heldKeys[usage] = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sendKey(code, down: true, repeat: true, flags: flags) }
                }
            }
        }
    }

    private func sendAsText(_ key: UIKey) -> Bool {
        switch key.keyCode {
        case .keyboardReturnOrEnter, .keypadEnter: model.client.sendKey(.returnKey)
        case .keyboardDeleteOrBackspace: model.client.sendKey(.backspace)
        case .keyboardTab: model.client.sendKey(.tab)
        case .keyboardEscape: model.client.sendKey(.escape)
        default:
            guard !key.modifierFlags.contains(.command), !key.characters.isEmpty,
                  key.characters.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) else { return false }
            model.client.sendText(key.characters, submitEnter: false)
        }
        return true
    }
}

struct VideoScreen: UIViewControllerRepresentable {
    let model: SessionModel

    func makeUIViewController(context: Context) -> VideoViewController { VideoViewController(model: model) }

    func updateUIViewController(_ controller: VideoViewController, context: Context) {
        _ = model.settings.trackpadMode
        _ = model.settings.zoom
        _ = model.settings.swapCtrlCmd
        _ = model.hostFeatures
        _ = model.videoSize
        _ = model.keyboardBarVisible
        controller.applySettings()
        if !model.keyboardBarVisible && !model.hudVisible && !model.remote.isShowing {
            DispatchQueue.main.async { if !controller.isFirstResponder { controller.becomeFirstResponder() } }
        }
    }
}
