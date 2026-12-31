import Foundation
import RevDeskCore
import XCTest
@testable import TabMonClientKit

private final class RecordingSink: TouchGestureSink {
    var events: [String] = []

    func pointer(_ action: PointerAction, button: PointerButton, x: UInt16, y: UInt16) {
        events.append("pointer \(action) \(button) \(x) \(y)")
    }
    func moveRel(dx: Int16, dy: Int16) { events.append("moveRel \(dx) \(dy)") }
    func scroll(_ phase: ScrollPhase, dx: Int16, dy: Int16, x: UInt16, y: UInt16) { events.append("scroll \(phase) \(dx) \(dy)") }
    func swipe(fingers: UInt8, direction: SwipeDirection, x: UInt16, y: UInt16) { events.append("swipe \(fingers) \(direction)") }
    func swipeTrack(_ phase: SwipeTrackPhase, axis: SwipeAxis, travel: Int32, velocity: Int32, x: UInt16, y: UInt16) {
        events.append("swipeTrack \(phase) \(axis)")
    }
    func toggleHud() { events.append("hud") }
    func longPressed() { events.append("long") }
    func dragStarted() { events.append("dragStarted") }
    func pinchZoom(scale: Double, focusX: Double, focusY: Double, panDx: Double, panDy: Double) { events.append("zoom") }
    func pinchZoomEnd() { events.append("zoomEnd") }
}

final class TouchGesturesTests: XCTestCase {
    private var sink: RecordingSink!
    private var g: TouchGestures!

    override func setUp() {
        sink = RecordingSink()
        g = TouchGestures(sink: sink, touchSlop: 10, longPressMs: 500)
        g.setViewSize(width: 1_000, height: 500)
    }

    func testTrackpadTapClicksAtCursor() {
        g.onTouch(.down, index: 0, ids: [1], xs: [100], ys: [100], time: 0)
        g.onTouch(.up, index: 0, ids: [1], xs: [101], ys: [100], time: 80)
        XCTAssertEqual(sink.events, ["pointer downHere left 0 0", "pointer upHere left 0 0"])
    }

    func testTouchModeTapClicksUnderFinger() {
        g.setMode(.touch)
        g.onTouch(.down, index: 0, ids: [1], xs: [500], ys: [250], time: 0)
        g.onTouch(.up, index: 0, ids: [1], xs: [500], ys: [250], time: 80)
        XCTAssertEqual(sink.events, [
            "pointer move left 32768 32768", "pointer down left 32768 32768", "pointer up left 32768 32768",
        ])
    }

    func testTouchModeDrag() {
        g.setMode(.touch)
        g.onTouch(.down, index: 0, ids: [1], xs: [0], ys: [0], time: 0)
        g.onTouch(.move, index: 0, ids: [1], xs: [50], ys: [0], time: 20)
        g.onTouch(.up, index: 0, ids: [1], xs: [50], ys: [0], time: 40)
        XCTAssertEqual(sink.events.first, "pointer move left 0 0")
        XCTAssertTrue(sink.events.contains("pointer down left 0 0"))
        XCTAssertEqual(sink.events.last, "pointer up left 3277 0")
    }

    func testTrackpadMoveIsRelative() {
        g.onTouch(.down, index: 0, ids: [1], xs: [100], ys: [100], time: 0)
        g.onTouch(.move, index: 0, ids: [1], xs: [200], ys: [100], time: 100)
        g.onTouch(.up, index: 0, ids: [1], xs: [200], ys: [100], time: 120)
        XCTAssertEqual(sink.events, ["moveRel 6554 0"])
    }

    func testLongPressIsRightClick() {
        g.onTouch(.down, index: 0, ids: [1], xs: [100], ys: [100], time: 0)
        XCTAssertEqual(g.nextDeadline, 500)
        g.onDeadline(now: 500)
        g.onTouch(.up, index: 0, ids: [1], xs: [100], ys: [100], time: 600)
        XCTAssertEqual(sink.events, ["long", "pointer downHere right 0 0", "pointer upHere right 0 0"])
    }

    func testTwoFingerTapIsRightClick() {
        g.onTouch(.down, index: 0, ids: [1], xs: [100], ys: [100], time: 0)
        g.onTouch(.pointerDown, index: 1, ids: [1, 2], xs: [100, 160], ys: [100, 100], time: 10)
        g.onTouch(.pointerUp, index: 1, ids: [1, 2], xs: [100, 160], ys: [100, 100], time: 90)
        g.onTouch(.up, index: 0, ids: [1], xs: [100], ys: [100], time: 100)
        XCTAssertEqual(sink.events, ["pointer downHere right 0 0", "pointer upHere right 0 0"])
    }

    func testTwoFingerMoveScrolls() {
        g.onTouch(.down, index: 0, ids: [1], xs: [100], ys: [100], time: 0)
        g.onTouch(.pointerDown, index: 1, ids: [1, 2], xs: [100, 160], ys: [100, 100], time: 10)
        g.onTouch(.move, index: 0, ids: [1, 2], xs: [100, 160], ys: [130, 130], time: 30)
        g.onTouch(.move, index: 0, ids: [1, 2], xs: [100, 160], ys: [160, 160], time: 50)
        XCTAssertEqual(sink.events.first, "scroll beganAtCursor 0 3932")
        XCTAssertEqual(sink.events.last, "scroll changed 0 3932")
    }

    func testThreeFingerTapTogglesHud() {
        g.onTouch(.down, index: 0, ids: [1], xs: [100], ys: [100], time: 0)
        g.onTouch(.pointerDown, index: 1, ids: [1, 2], xs: [100, 150], ys: [100, 100], time: 5)
        g.onTouch(.pointerDown, index: 2, ids: [1, 2, 3], xs: [100, 150, 200], ys: [100, 100, 100], time: 10)
        g.onTouch(.up, index: 0, ids: [1, 2, 3], xs: [100, 150, 200], ys: [100, 100, 100], time: 100)
        XCTAssertEqual(sink.events, ["hud"])
    }

    func testThreeFingerSwipeWithoutTracking() {
        g.onTouch(.down, index: 0, ids: [1], xs: [100], ys: [300], time: 0)
        g.onTouch(.pointerDown, index: 1, ids: [1, 2], xs: [100, 150], ys: [300, 300], time: 5)
        g.onTouch(.pointerDown, index: 2, ids: [1, 2, 3], xs: [100, 150, 200], ys: [300, 300, 300], time: 10)
        g.onTouch(.move, index: 0, ids: [1, 2, 3], xs: [100, 150, 200], ys: [200, 200, 200], time: 60)
        XCTAssertEqual(sink.events, ["swipe 3 up"])
    }

    func testInputPositionRounding() {
        XCTAssertEqual(TouchGestures.toInputPosition(-5, size: 100), 0)
        XCTAssertEqual(TouchGestures.toInputPosition(100, size: 100), 65_535)
        XCTAssertEqual(TouchGestures.toInputPosition(50, size: 100), 32_768)
    }
}
