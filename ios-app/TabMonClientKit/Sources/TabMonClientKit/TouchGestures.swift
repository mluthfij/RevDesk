import Foundation
import RevDeskCore

/// Receives what `TouchGestures` recognised, on the thread that feeds it (the main thread).
public protocol TouchGestureSink: AnyObject {
    /// Pointer action and wire position (ignored for the `*Here` actions).
    func pointer(_ action: PointerAction, button: PointerButton, x: UInt16, y: UInt16)
    /// Relative cursor movement (trackpad mode), wire units.
    func moveRel(dx: Int16, dy: Int16)
    /// Finger travel since the last call and the fingers' position, wire units.
    func scroll(_ phase: ScrollPhase, dx: Int16, dy: Int16, x: UInt16, y: UInt16)
    /// One three-finger swipe (hosts that do not follow swipes).
    func swipe(fingers: UInt8, direction: SwipeDirection, x: UInt16, y: UInt16)
    /// A three-finger swipe that follows the fingers (hosts with `.swipeTracking`).
    func swipeTrack(_ phase: SwipeTrackPhase, axis: SwipeAxis, travel: Int32, velocity: Int32, x: UInt16, y: UInt16)
    func toggleHud()
    /// A long press just became a right click: time for haptic feedback.
    func longPressed()
    /// Trackpad tap-and-drag just locked the left button.
    func dragStarted()
    /// Two-finger local pinch zoom update (view points); only with zoom enabled.
    func pinchZoom(scale: Double, focusX: Double, focusY: Double, panDx: Double, panDy: Double)
    func pinchZoomEnd()
}

/// Turns touches on the video into mouse and scroll commands for the Mac. Port of the Android
/// client's `TouchGestures`, so both tablets behave the same:
///
/// ```
/// tap                  left click
/// touch and move       left drag (touch mode) / move the cursor (trackpad mode)
/// hold still          right click
/// two-finger tap       right click
/// two-finger move      scroll that follows the fingers; a flick glides on
/// three-finger tap     show / hide the HUD
/// three-finger swipe   Mission Control, App Exposé, Spaces
/// ```
///
/// Positions come in as view points and leave as wire units (0…65535 across the video). Times are
/// milliseconds on one monotonic clock.
public final class TouchGestures {
    public enum Mode: Sendable {
        /// Direct touchscreen: the cursor jumps to the finger.
        case touch
        /// Relative trackpad: one finger steers the cursor from anywhere.
        case trackpad
    }

    public enum Action: Sendable {
        case down, pointerDown, move, pointerUp, up, cancel
    }

    public static let multiTapMs: Int64 = 600
    static let swipeDp = 40.0
    static let swipeTrackDp = 14.0
    static let multiStartGraceMs: Int64 = 35
    static let maxCentroidJumpDp = 180.0
    static let pinchSlopDp = 18.0
    static let pinchMinSpanDp = 24.0
    static let pinchDominanceRatio = 1.25
    static let pinchOppositeCos = -0.35
    static let doubleTapMs: Int64 = 400

    static let decayPerMs = 0.998
    private static let decayRate = -log(decayPerMs)
    static let minFlingDpPerMs = 0.25
    static let maxFlingDpPerMs = 8.0
    static let stopDpPerMs = 0.01
    static let maxGlideMs: Int64 = 3_000
    private static let maxFrameMs: Int64 = 50
    static let velocityWindowMs: Int64 = 100
    static let velocityStaleMs: Int64 = 50

    private enum State { case idle, pending, dragging, multi, scrolling, ignoring, movingRel, draggingRel, zooming, swiping }

    private static let samples = 20

    private weak var sink: TouchGestureSink?
    private let slop: Double
    private let scrollSlop: Double
    private let swipeThreshold: Double
    private let swipeTrackThreshold: Double
    private let tapDragRadius: Double
    private let maxCentroidJump: Double
    private let pinchSlop: Double
    private let pinchMinSpan: Double
    private let pinchFingerMin: Double
    private let longPressMs: Int64
    private let minFlingSpeed: Double
    private let maxFlingSpeed: Double
    private let stopSpeed: Double

    public private(set) var mode: Mode = .trackpad
    private var zoomEnabled = false
    private var swipeTracking = false
    private var swipeAxis: SwipeAxis = .horizontal
    private var swipeSent: Int64 = 0
    private var viewWidth = 1.0
    private var viewHeight = 1.0

    private var state: State = .idle
    private var downTime: Int64 = 0
    private var maxPointers = 0

    private var primaryId = 0
    private var downX = 0.0, downY = 0.0, lastX = 0.0, lastY = 0.0
    private var stoppedGlide = false
    private var tapDragArmed = false
    private var lastTapTime: Int64 = -1
    private var lastTapX = 0.0, lastTapY = 0.0
    private var relTravelX = 0.0, relTravelY = 0.0
    private var relSentX: Int64 = 0, relSentY: Int64 = 0

    private var startPoints: [Int: (Double, Double)] = [:]
    private var fingersMoved = false
    private var tapX = 0.0, tapY = 0.0
    private var centroidX = 0.0, centroidY = 0.0
    private var refX = 0.0, refY = 0.0
    private var startSpan = 0.0, refSpan = 0.0
    private var travelX = 0.0, travelY = 0.0
    private var sentX: Int64 = 0, sentY: Int64 = 0

    private var sampleT = [Int64](repeating: 0, count: samples)
    private var sampleX = [Double](repeating: 0, count: samples)
    private var sampleY = [Double](repeating: 0, count: samples)
    private var sampleHead = 0
    private var sampleCount = 0
    private var lastMoveTime: Int64 = 0

    private var gliding = false
    private var glideBegan = false
    private var vx = 0.0, vy = 0.0
    private var glideStart: Int64 = 0, glideLast: Int64 = 0

    /// `touchSlop` in points (UIKit uses about 10), `longPressMs` (about 500).
    public init(sink: TouchGestureSink, touchSlop: Double = 10, longPressMs: Int64 = 500) {
        self.sink = sink
        let density = 1.0  // UIKit points are already density-independent
        slop = touchSlop
        scrollSlop = max(4 * density, touchSlop * 0.65)
        swipeThreshold = max(touchSlop * 3, Self.swipeDp * density)
        swipeTrackThreshold = max(touchSlop, Self.swipeTrackDp * density)
        tapDragRadius = max(touchSlop * 4, 36 * density)
        maxCentroidJump = Self.maxCentroidJumpDp * density
        pinchSlop = max(touchSlop * 1.6, Self.pinchSlopDp * density)
        pinchMinSpan = Self.pinchMinSpanDp * density
        pinchFingerMin = max(4 * density, touchSlop * 0.65)
        self.longPressMs = longPressMs
        minFlingSpeed = Self.minFlingDpPerMs * density
        maxFlingSpeed = Self.maxFlingDpPerMs * density
        stopSpeed = Self.stopDpPerMs * density
    }

    public func setMode(_ newMode: Mode) {
        guard mode != newMode else { return }
        cancel()
        mode = newMode
        lastTapTime = -1
    }

    public func setZoomEnabled(_ enabled: Bool) {
        guard zoomEnabled != enabled else { return }
        zoomEnabled = enabled
        if !enabled && state == .zooming {
            sink?.pinchZoomEnd()
            state = .ignoring
        }
    }

    /// Whether the host follows a swipe as it moves (`inputFeatures`); otherwise one swipe per gesture.
    public func setSwipeTracking(_ enabled: Bool) {
        guard swipeTracking != enabled else { return }
        swipeTracking = enabled
        if !enabled && state == .swiping {
            emitSwipeTrack(.cancelled, velocity: 0)
            state = .ignoring
        }
    }

    public func setViewSize(width: Double, height: Double) {
        viewWidth = max(1, width)
        viewHeight = max(1, height)
    }

    /// One touch event. `index` is the touch that went down or up (for `pointerDown` / `pointerUp`);
    /// `ids`, `xs`, `ys` are every touch on the view, including that one.
    public func onTouch(_ action: Action, index: Int, ids: [Int], xs: [Double], ys: [Double], time: Int64) {
        let count = ids.count
        guard count > 0 else { return }
        // The deadline passed but its timer has not run yet: it still wins over this event.
        if state == .pending && !tapDragArmed && action != .down && time >= downTime + longPressMs { onDeadline(now: time) }
        switch action {
        case .down: down(id: ids[0], x: xs[0], y: ys[0], time: time)
        case .pointerDown: if index < count { pointerDown(index, ids, xs, ys) }
        case .move: move(ids, xs, ys, time)
        case .pointerUp: if index < count { pointerUp(index, ids, xs, ys, time) }
        case .up: up(ids, xs, ys, time)
        case .cancel: cancel()
        }
    }

    /// When `onDeadline` is due (the long press), or nil when nothing is pending.
    public var nextDeadline: Int64? { state == .pending && !tapDragArmed ? downTime + longPressMs : nil }

    public func onDeadline(now: Int64) {
        guard state == .pending, !tapDragArmed, now >= downTime + longPressMs else { return }
        state = .ignoring
        lastTapTime = -1
        sink?.longPressed()
        if mode == .trackpad { clickHere(.right) } else { click(.right, downX, downY) }
    }

    /// True while a flick glides: call `onFrame` every display frame until it is false.
    public var isAnimating: Bool { gliding }

    public func onFrame(now: Int64) {
        guard gliding else { return }
        let dt = min(now - glideLast, Self.maxFrameMs)
        guard dt > 0 else { return }
        glideLast = now
        let decay = pow(Self.decayPerMs, Double(dt))
        travelX += vx * (1 - decay) / Self.decayRate
        travelY += vy * (1 - decay) / Self.decayRate
        vx *= decay
        vy *= decay
        emitScroll(glideBegan ? .momentum : .momentumBegan)
        glideBegan = true
        if hypot(vx, vy) < stopSpeed || now - glideStart >= Self.maxGlideMs {
            gliding = false
            emitScroll(.momentumEnded)
        }
    }

    /// Ends whatever is open, so the Mac never keeps a button held or a scroll going.
    public func cancel() {
        finishOpenGesture()
        stopGlide()
    }

    // MARK: - Touch phases

    private func down(id: Int, x: Double, y: Double, time: Int64) {
        finishOpenGesture()  // an up went missing
        stoppedGlide = gliding
        stopGlide()
        state = .pending
        downTime = time
        maxPointers = 1
        primaryId = id
        downX = x; lastX = x
        downY = y; lastY = y
        relTravelX = 0; relTravelY = 0
        relSentX = 0; relSentY = 0
        tapDragArmed = mode == .trackpad && !stoppedGlide && lastTapTime >= 0
            && time - lastTapTime <= Self.doubleTapMs
            && hypot(x - lastTapX, y - lastTapY) <= tapDragRadius
        startPoints = [id: (x, y)]
        if mode == .touch {
            sink?.pointer(.move, button: .left, x: wireX(x), y: wireY(y))  // the cursor comes to the finger
        }
    }

    private func pointerDown(_ index: Int, _ ids: [Int], _ xs: [Double], _ ys: [Double]) {
        let count = ids.count
        startPoints[ids[index]] = (xs[index], ys[index])
        switch state {
        case .pending:
            tapDragArmed = false
            lastTapTime = -1
            enterMulti(ids, xs, ys, alreadyMoved: false)
        case .movingRel:
            lastTapTime = -1
            enterMulti(ids, xs, ys, alreadyMoved: true)
        case .scrolling:
            if count >= 3 {
                emitScroll(.ended)
                stopGlide()
                enterMulti(ids, xs, ys, alreadyMoved: true)
            } else {
                maxPointers = max(maxPointers, count)
                resetCentroid(xs, ys, skip: -1)
            }
        case .multi:
            let previousMax = maxPointers
            maxPointers = max(maxPointers, count)
            resetCentroid(xs, ys, skip: -1)
            if count == 2 { resetSpan(xs, ys) } else { startSpan = 0; refSpan = 0 }
            if maxPointers > previousMax && (!fingersMoved || maxPointers == 3) {
                tapX = centroidX
                tapY = centroidY
            }
        case .zooming:
            if count >= 3 {
                sink?.pinchZoomEnd()
                enterMulti(ids, xs, ys, alreadyMoved: true)
            }
        default:
            break
        }
    }

    private func enterMulti(_ ids: [Int], _ xs: [Double], _ ys: [Double], alreadyMoved: Bool) {
        state = .multi
        maxPointers = ids.count
        fingersMoved = alreadyMoved
        travelX = 0; travelY = 0
        sentX = 0; sentY = 0
        for i in ids.indices { startPoints[ids[i]] = (xs[i], ys[i]) }
        resetCentroid(xs, ys, skip: -1)
        if ids.count == 2 { resetSpan(xs, ys) } else { startSpan = 0; refSpan = 0 }
        tapX = centroidX
        tapY = centroidY
    }

    private func move(_ ids: [Int], _ xs: [Double], _ ys: [Double], _ time: Int64) {
        let count = ids.count
        switch state {
        case .pending:
            guard let i = ids.firstIndex(of: primaryId) else { return }
            lastX = xs[i]
            lastY = ys[i]
            let dist = hypot(lastX - downX, lastY - downY)
            guard dist > slop else { return }
            if mode == .trackpad {
                // Wait briefly for a 2nd / 3rd finger that lands slightly after the first.
                if !tapDragArmed && time - downTime < Self.multiStartGraceMs && dist < slop * 2.5 { return }
                relTravelX = lastX - downX
                relTravelY = lastY - downY
                if tapDragArmed {
                    state = .draggingRel
                    lastTapTime = -1
                    sink?.dragStarted()
                    sink?.pointer(.downDragHere, button: .left, x: 0, y: 0)
                } else {
                    state = .movingRel
                }
                emitMoveRel()
            } else {
                state = .dragging
                sink?.pointer(.down, button: .left, x: wireX(downX), y: wireY(downY))
                sink?.pointer(.move, button: .left, x: wireX(lastX), y: wireY(lastY))
            }
        case .dragging:
            guard let i = ids.firstIndex(of: primaryId), xs[i] != lastX || ys[i] != lastY else { return }
            lastX = xs[i]
            lastY = ys[i]
            sink?.pointer(.move, button: .left, x: wireX(lastX), y: wireY(lastY))
        case .movingRel, .draggingRel:
            guard let i = ids.firstIndex(of: primaryId), xs[i] != lastX || ys[i] != lastY else { return }
            relTravelX += xs[i] - lastX
            relTravelY += ys[i] - lastY
            lastX = xs[i]
            lastY = ys[i]
            emitMoveRel()
        case .multi:
            track(xs, ys)
            if !fingersMoved {
                for i in 0..<count {
                    if let start = startPoints[ids[i]], hypot(xs[i] - start.0, ys[i] - start.1) > slop {
                        fingersMoved = true
                        break
                    }
                }
            }
            if maxPointers == 3 && count >= 3 {
                let absX = abs(travelX), absY = abs(travelY)
                if swipeTracking {
                    if max(absX, absY) >= swipeTrackThreshold {
                        swipeAxis = absX >= absY ? .horizontal : .vertical
                        state = .swiping
                        sampleCount = 0
                        addSample(time)
                        emitSwipeTrack(.began, velocity: 0)
                    }
                    return
                }
                if max(absX, absY) >= swipeThreshold {
                    let direction: SwipeDirection = absX >= absY
                        ? (travelX < 0 ? .left : .right)
                        : (travelY < 0 ? .up : .down)
                    state = .ignoring
                    sink?.swipe(fingers: 3, direction: direction, x: wireX(tapX), y: wireY(tapY))
                    return
                }
            }
            if zoomEnabled && maxPointers == 2 && count == 2 {
                let span = twoFingerSpan(xs, ys)
                if span >= pinchMinSpan {
                    if startSpan < pinchMinSpan {
                        startSpan = span
                        refSpan = span
                        startPoints[ids[0]] = (xs[0], ys[0])
                        startPoints[ids[1]] = (xs[1], ys[1])
                    } else {
                        let spanDelta = abs(span - startSpan)
                        let spanStep = abs(span - refSpan)
                        let centroidTravel = hypot(travelX, travelY)
                        if spanStep <= maxCentroidJump * 2 && spanDelta > pinchSlop
                            && spanDelta > centroidTravel * Self.pinchDominanceRatio
                            && isOppositePinchMotion(ids, xs, ys) {
                            state = .zooming
                            let scale = span / refSpan
                            refSpan = span
                            sink?.pinchZoom(scale: scale, focusX: centroidX, focusY: centroidY, panDx: 0, panDy: 0)
                            return
                        }
                    }
                }
            }
            if maxPointers == 2 && count >= 2 && hypot(travelX, travelY) > scrollSlop {
                state = .scrolling
                sampleCount = 0
                addSample(time)
                emitScroll(.began)  // carries the travel so far: nothing is lost
            }
        case .swiping:
            if track(xs, ys) {
                addSample(time)
                emitSwipeTrack(.changed, velocity: 0)
            }
        case .scrolling:
            if track(xs, ys) {
                addSample(time)
                emitScroll(.changed)
            }
        case .zooming:
            guard count == 2 else { return }
            let prevX = refX, prevY = refY
            guard centroid(xs, ys, skip: -1) else { return }
            let panDx = centroidX - prevX, panDy = centroidY - prevY
            let span = twoFingerSpan(xs, ys)
            if hypot(panDx, panDy) > maxCentroidJump || span < pinchMinSpan { return }
            if abs(span - refSpan) > maxCentroidJump * 2 { return }
            let scale = refSpan >= pinchMinSpan ? span / refSpan : 1
            refX = centroidX
            refY = centroidY
            refSpan = span
            if abs(scale - 1) > 0.002 || hypot(panDx, panDy) > 0.5 {
                sink?.pinchZoom(scale: scale, focusX: centroidX, focusY: centroidY, panDx: panDx, panDy: panDy)
            }
        default:
            break
        }
    }

    private func pointerUp(_ index: Int, _ ids: [Int], _ xs: [Double], _ ys: [Double], _ time: Int64) {
        move(ids, xs, ys, time)  // where the fingers were as one lifted
        switch state {
        case .dragging:
            if ids[index] == primaryId {
                sink?.pointer(.up, button: .left, x: wireX(lastX), y: wireY(lastY))
                state = .ignoring
            }
        case .draggingRel:
            if ids[index] == primaryId {
                sink?.pointer(.upHere, button: .left, x: 0, y: 0)
                state = .ignoring
            }
        case .multi, .scrolling:
            resetCentroid(xs, ys, skip: index)  // the rest carry on without a jump
        case .zooming:
            sink?.pinchZoomEnd()
            state = .ignoring
        case .swiping:
            endSwipe(time)
            state = .ignoring
        default:
            break
        }
    }

    private func up(_ ids: [Int], _ xs: [Double], _ ys: [Double], _ time: Int64) {
        move(ids, xs, ys, time)
        switch state {
        case .pending:
            if !stoppedGlide {
                if mode == .trackpad {
                    clickHere(.left)
                    if tapDragArmed {
                        lastTapTime = -1
                    } else {
                        lastTapTime = time
                        lastTapX = downX
                        lastTapY = downY
                    }
                } else {
                    click(.left, downX, downY)
                }
            }
        case .dragging:
            sink?.pointer(.up, button: .left, x: wireX(lastX), y: wireY(lastY))
        case .draggingRel:
            sink?.pointer(.upHere, button: .left, x: 0, y: 0)
        case .movingRel:
            lastTapTime = -1
        case .multi:
            if !fingersMoved && time - downTime <= Self.multiTapMs {
                if maxPointers == 2 {
                    if mode == .trackpad { clickHere(.right) } else { click(.right, tapX, tapY) }
                } else if maxPointers == 3 {
                    sink?.toggleHud()
                }
            }
        case .scrolling:
            emitScroll(.ended)
            if releaseVelocity(now: time) { startGlide(time) }
        case .zooming:
            sink?.pinchZoomEnd()
        case .swiping:
            endSwipe(time)
        default:
            break
        }
        state = .idle
    }

    // MARK: - Helpers

    private func finishOpenGesture() {
        switch state {
        case .dragging: sink?.pointer(.up, button: .left, x: wireX(lastX), y: wireY(lastY))
        case .draggingRel: sink?.pointer(.upHere, button: .left, x: 0, y: 0)
        case .scrolling: emitScroll(.ended)
        case .zooming: sink?.pinchZoomEnd()
        case .swiping: emitSwipeTrack(.cancelled, velocity: 0)  // snaps the Space back
        default: break
        }
        tapDragArmed = false
        state = .idle
    }

    private func click(_ button: PointerButton, _ x: Double, _ y: Double) {
        let wx = wireX(x), wy = wireY(y)
        sink?.pointer(.down, button: button, x: wx, y: wy)
        sink?.pointer(.up, button: button, x: wx, y: wy)
    }

    private func clickHere(_ button: PointerButton) {
        sink?.pointer(.downHere, button: button, x: 0, y: 0)
        sink?.pointer(.upHere, button: button, x: 0, y: 0)
    }

    private func emitMoveRel() {
        let totalX = Int64((relTravelX / viewWidth * InputMapping.fullScale).rounded())
        let totalY = Int64((relTravelY / viewHeight * InputMapping.fullScale).rounded())
        let dx = Self.clampS16(totalX - relSentX)
        let dy = Self.clampS16(totalY - relSentY)
        guard dx != 0 || dy != 0 else { return }
        relSentX += Int64(dx)
        relSentY += Int64(dy)
        sink?.moveRel(dx: dx, dy: dy)
    }

    @discardableResult
    private func centroid(_ xs: [Double], _ ys: [Double], skip: Int) -> Bool {
        var sx = 0.0, sy = 0.0, n = 0.0
        for i in xs.indices where i != skip {
            sx += xs[i]
            sy += ys[i]
            n += 1
        }
        guard n > 0 else { return false }
        centroidX = sx / n
        centroidY = sy / n
        return true
    }

    private func resetCentroid(_ xs: [Double], _ ys: [Double], skip: Int) {
        guard centroid(xs, ys, skip: skip) else { return }
        refX = centroidX
        refY = centroidY
    }

    private func resetSpan(_ xs: [Double], _ ys: [Double]) {
        let span = twoFingerSpan(xs, ys)
        startSpan = span >= pinchMinSpan ? span : 0
        refSpan = startSpan
    }

    private func twoFingerSpan(_ xs: [Double], _ ys: [Double]) -> Double { hypot(xs[1] - xs[0], ys[1] - ys[0]) }

    private func isOppositePinchMotion(_ ids: [Int], _ xs: [Double], _ ys: [Double]) -> Bool {
        guard let s0 = startPoints[ids[0]], let s1 = startPoints[ids[1]] else { return false }
        let v0x = xs[0] - s0.0, v0y = ys[0] - s0.1
        let v1x = xs[1] - s1.0, v1y = ys[1] - s1.1
        let mag0 = hypot(v0x, v0y), mag1 = hypot(v1x, v1y)
        guard mag0 >= pinchFingerMin, mag1 >= pinchFingerMin else { return false }
        return (v0x * v1x + v0y * v1y) / (mag0 * mag1) < Self.pinchOppositeCos
    }

    /// Adds the centroid's movement to the travel; true if it moved.
    @discardableResult
    private func track(_ xs: [Double], _ ys: [Double]) -> Bool {
        guard centroid(xs, ys, skip: -1) else { return false }
        let dx = centroidX - refX, dy = centroidY - refY
        refX = centroidX
        refY = centroidY
        if dx == 0 && dy == 0 { return false }
        if hypot(dx, dy) > maxCentroidJump { return false }
        travelX += dx
        travelY += dy
        return true
    }

    /// Sends the travel not reported yet, in whole wire units, from the running total (no drift).
    private func emitScroll(_ phase: ScrollPhase) {
        let totalX = Int64((travelX / viewWidth * InputMapping.fullScale).rounded())
        let totalY = Int64((travelY / viewHeight * InputMapping.fullScale).rounded())
        let dx = Self.clampS16(totalX - sentX)
        let dy = Self.clampS16(totalY - sentY)
        sentX += Int64(dx)
        sentY += Int64(dy)
        let wirePhase: ScrollPhase = phase == .began && mode == .trackpad ? .beganAtCursor : phase
        sink?.scroll(wirePhase, dx: dx, dy: dy, x: wireX(centroidX), y: wireY(centroidY))
    }

    private func emitSwipeTrack(_ phase: SwipeTrackPhase, velocity: Int32) {
        let along = swipeAxis == .horizontal ? travelX / viewWidth : travelY / viewHeight
        let travel = Int64((along * InputMapping.fullScale).rounded())
        if phase == .changed && travel == swipeSent { return }
        swipeSent = travel
        let clamped = Int32(clamping: travel)
        sink?.swipeTrack(phase, axis: swipeAxis, travel: clamped, velocity: velocity, x: wireX(tapX), y: wireY(tapY))
    }

    private func endSwipe(_ time: Int64) {
        var velocity: Int32 = 0
        if releaseVelocity(now: time) {
            let perMs = swipeAxis == .horizontal ? vx / viewWidth : vy / viewHeight
            let limit = 50 * InputMapping.fullScale
            velocity = Int32(clamping: Int64(max(-limit, min(limit, (perMs * 1_000 * InputMapping.fullScale).rounded()))))
        }
        emitSwipeTrack(.ended, velocity: velocity)
    }

    private func addSample(_ time: Int64) {
        sampleT[sampleHead] = time
        sampleX[sampleHead] = travelX
        sampleY[sampleHead] = travelY
        sampleHead = (sampleHead + 1) % Self.samples
        if sampleCount < Self.samples { sampleCount += 1 }
        lastMoveTime = time
    }

    /// Least-squares finger velocity at release, points per ms; false if the fingers had come to rest.
    private func releaseVelocity(now: Int64) -> Bool {
        guard sampleCount >= 2, now - lastMoveTime <= Self.velocityStaleMs else { return false }
        var n = 0.0, st = 0.0, sx = 0.0, sy = 0.0, stt = 0.0, stx = 0.0, sty = 0.0
        for k in 0..<sampleCount {
            let i = (sampleHead - 1 - k + Self.samples) % Self.samples
            let t = Double(sampleT[i] - now)
            if t < -Double(Self.velocityWindowMs) { break }
            n += 1
            st += t
            sx += sampleX[i]
            sy += sampleY[i]
            stt += t * t
            stx += t * sampleX[i]
            sty += t * sampleY[i]
        }
        let den = n * stt - st * st
        guard n >= 2, den >= 1e-9 else { return false }
        vx = (n * stx - st * sx) / den
        vy = (n * sty - st * sy) / den
        return true
    }

    private func startGlide(_ time: Int64) {
        let speed = hypot(vx, vy)
        guard speed >= minFlingSpeed else { return }
        if speed > maxFlingSpeed {
            vx *= maxFlingSpeed / speed
            vy *= maxFlingSpeed / speed
        }
        gliding = true
        glideBegan = false
        glideStart = time
        glideLast = time
    }

    private func stopGlide() {
        guard gliding else { return }
        gliding = false
        if glideBegan { emitScroll(.momentumEnded) }
    }

    private func wireX(_ x: Double) -> UInt16 { Self.toInputPosition(x, size: viewWidth) }
    private func wireY(_ y: Double) -> UInt16 { Self.toInputPosition(y, size: viewHeight) }

    /// A position as a fraction of the view, 0…65535 (same rounding as the Android client).
    public static func toInputPosition(_ position: Double, size: Double) -> UInt16 {
        guard size > 0 else { return 0 }
        let fraction = position / size
        if fraction <= 0 { return 0 }
        if fraction >= 1 { return UInt16.max }
        return UInt16((fraction * InputMapping.fullScale).rounded())
    }

    private static func clampS16(_ value: Int64) -> Int16 { Int16(clamping: value) }
}
