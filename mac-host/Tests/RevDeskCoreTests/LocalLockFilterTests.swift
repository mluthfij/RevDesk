import XCTest
@testable import RevDeskCore

final class LocalLockFilterTests: XCTestCase {
    typealias T = LocalLockFilter.EventType
    typealias F = LocalLockFilter.Flags

    func testTabletEventsAlwaysPassAndNeverUnlock() {
        var filter = LocalLockFilter()
        // Ctrl+C typed from the tablet is a copy, not an unlock.
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: true, keyCode: 8, flags: F.control, timestamp: 0), .pass)
        for type in [T.mouseMoved, T.leftMouseDown, T.leftMouseDragged, T.leftMouseUp, T.scrollWheel, T.keyUp, T.flagsChanged] {
            XCTAssertEqual(filter.decide(type: type, fromTablet: true, timestamp: 0), .pass)
        }
        // Five tablet clicks are not the Mac's five-click unlock either.
        for i in 0..<6 {
            XCTAssertEqual(filter.decide(type: T.leftMouseDown, fromTablet: true, timestamp: Double(i) * 0.1), .pass)
        }
    }

    func testLocalHardwareIsDropped() {
        var filter = LocalLockFilter()
        let types = [
            T.keyDown, T.keyUp, T.flagsChanged, T.mouseMoved, T.leftMouseDragged, T.rightMouseDown, T.rightMouseUp,
            T.leftMouseUp, T.scrollWheel, T.gesture, T.magnify, T.swipe, T.rotate, T.smartMagnify, T.pressure,
            T.otherMouseDown, T.otherMouseUp, T.tabletPointer,
        ]
        for type in types {
            XCTAssertEqual(filter.decide(type: type, fromTablet: false, keyCode: 0, timestamp: 0), .drop, "type \(type)")
        }
    }

    func testCtrlCOnTheMacUnlocks() {
        var filter = LocalLockFilter()
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: 0, timestamp: 0), .drop)  // plain c
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: F.control, timestamp: 0),
                       .unlock(.macShortcut))
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: F.control | F.shift, timestamp: 0),
                       .unlock(.macShortcut))
    }

    func testCtrlWithCommandOrOptionOrOtherKeyDoesNotUnlock() {
        var filter = LocalLockFilter()
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: F.control | F.command, timestamp: 0), .drop)
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: F.control | F.option, timestamp: 0), .drop)
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 9, flags: F.control, timestamp: 0), .drop)  // Ctrl+V
    }

    func testControlTrackedFromFlagsChangedWhenKeyEventLacksTheFlag() {
        var filter = LocalLockFilter()
        XCTAssertEqual(filter.decide(type: T.flagsChanged, fromTablet: false, keyCode: 59, flags: F.control, timestamp: 0), .drop)
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: 0, timestamp: 0), .unlock(.macShortcut))

        var released = LocalLockFilter()
        _ = released.decide(type: T.flagsChanged, fromTablet: false, keyCode: 62, flags: F.control, timestamp: 0)
        _ = released.decide(type: T.flagsChanged, fromTablet: false, keyCode: 62, flags: 0, timestamp: 0)
        XCTAssertEqual(released.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: 0, timestamp: 0), .drop)
    }

    func testControlHeldWhenLockEngagedCountsForCtrlC() {
        var filter = LocalLockFilter(heldKeys: [59])
        XCTAssertEqual(filter.decide(type: T.keyDown, fromTablet: false, keyCode: 8, flags: 0, timestamp: 0), .unlock(.macShortcut))
    }

    func testFiveQuickClicksUnlock() {
        var filter = LocalLockFilter()
        for i in 0..<4 {
            XCTAssertEqual(filter.decide(type: T.leftMouseDown, fromTablet: false, timestamp: Double(i) * 0.3), .drop)
        }
        XCTAssertEqual(filter.decide(type: T.leftMouseDown, fromTablet: false, timestamp: 1.2), .unlock(.macClicks))
    }

    func testSlowClicksDoNotUnlock() {
        var filter = LocalLockFilter()
        for i in 0..<10 {
            XCTAssertEqual(filter.decide(type: T.leftMouseDown, fromTablet: false, timestamp: Double(i) * 0.6), .drop, "click \(i)")
        }
    }

    func testTabletClicksDoNotCountTowardsLocalClicks() {
        var filter = LocalLockFilter()
        for i in 0..<4 { _ = filter.decide(type: T.leftMouseDown, fromTablet: false, timestamp: Double(i) * 0.1) }
        _ = filter.decide(type: T.leftMouseDown, fromTablet: true, timestamp: 0.45)
        XCTAssertEqual(filter.decide(type: T.leftMouseDown, fromTablet: false, timestamp: 0.5), .unlock(.macClicks))
    }

    func testKeysAndButtonsHeldAtLockTimeMayBeReleasedOnce() {
        var filter = LocalLockFilter(heldKeys: [0, 56], heldButtons: [0, 1])
        XCTAssertEqual(filter.decide(type: T.keyUp, fromTablet: false, keyCode: 0, timestamp: 0), .pass)
        XCTAssertEqual(filter.decide(type: T.keyUp, fromTablet: false, keyCode: 0, timestamp: 0), .drop)  // only once
        XCTAssertEqual(filter.decide(type: T.flagsChanged, fromTablet: false, keyCode: 56, flags: 0, timestamp: 0), .pass)  // shift up
        XCTAssertEqual(filter.decide(type: T.keyUp, fromTablet: false, keyCode: 1, timestamp: 0), .drop)  // not held at lock
        XCTAssertEqual(filter.decide(type: T.leftMouseUp, fromTablet: false, timestamp: 0), .pass)
        XCTAssertEqual(filter.decide(type: T.leftMouseUp, fromTablet: false, timestamp: 0), .drop)
        XCTAssertEqual(filter.decide(type: T.rightMouseUp, fromTablet: false, mouseButton: 1, timestamp: 0), .pass)
        XCTAssertEqual(filter.decide(type: T.otherMouseUp, fromTablet: false, mouseButton: 2, timestamp: 0), .drop)
        XCTAssertTrue(filter.releasableKeys.isEmpty)
        XCTAssertTrue(filter.releasableButtons.isEmpty)
    }

    func testMediaKeysDroppedOtherSystemEventsPass() {
        var filter = LocalLockFilter()
        XCTAssertEqual(filter.decide(type: T.systemDefined, fromTablet: false, systemSubtype: 8, timestamp: 0), .drop)
        XCTAssertEqual(filter.decide(type: T.systemDefined, fromTablet: false, systemSubtype: 7, timestamp: 0), .pass)
        XCTAssertEqual(filter.decide(type: T.null, fromTablet: false, timestamp: 0), .pass)
    }

    func testCategories() {
        XCTAssertEqual(LocalLockFilter.category(of: T.keyDown), .key)
        XCTAssertEqual(LocalLockFilter.category(of: T.mouseMoved), .pointer)
        XCTAssertEqual(LocalLockFilter.category(of: T.scrollWheel), .scroll)
        XCTAssertEqual(LocalLockFilter.category(of: T.magnify), .gesture)
        XCTAssertEqual(LocalLockFilter.category(of: T.systemDefined), .system)
        XCTAssertEqual(LocalLockFilter.category(of: 99), .other)
    }
}
