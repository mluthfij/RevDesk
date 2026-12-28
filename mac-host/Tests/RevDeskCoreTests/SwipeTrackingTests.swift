import XCTest
@testable import RevDeskCore

final class SwipeTrackingTests: XCTestCase {
    func testProgressFollowsTheFingers() {
        // Half the tablet's width to the right: the Space on the left is half way in.
        XCTAssertEqual(SwipeTracking.progress(axis: .horizontal, travel: 32_768), 0.5, accuracy: 0.001)
        XCTAssertEqual(SwipeTracking.progress(axis: .horizontal, travel: -65_535), -1.0, accuracy: 0.001)
        // Fingers up (negative y travel) open Mission Control: positive progress.
        XCTAssertEqual(SwipeTracking.progress(axis: .vertical, travel: -16_384), 0.25, accuracy: 0.001)
        XCTAssertEqual(SwipeTracking.progress(axis: .vertical, travel: 16_384), -0.25, accuracy: 0.001)
        XCTAssertEqual(SwipeTracking.speed(axis: .vertical, velocity: -65_535), 1.0, accuracy: 0.001)
    }

    func testReleaseDecidesLikeATrackpad() {
        // Far enough, released at rest: completes.
        XCTAssertTrue(SwipeTracking.shouldComplete(progress: 0.4, speed: 0))
        XCTAssertTrue(SwipeTracking.shouldComplete(progress: -0.4, speed: 0))
        // Not far, released at rest: snaps back.
        XCTAssertFalse(SwipeTracking.shouldComplete(progress: 0.2, speed: 0))
        // Not far, but flicked on: completes.
        XCTAssertTrue(SwipeTracking.shouldComplete(progress: 0.1, speed: 0.8))
        XCTAssertTrue(SwipeTracking.shouldComplete(progress: -0.1, speed: -0.8))
        // Far, but flicked back: snaps back.
        XCTAssertFalse(SwipeTracking.shouldComplete(progress: 0.6, speed: -0.8))
        // Practically no travel: never completes, however fast.
        XCTAssertFalse(SwipeTracking.shouldComplete(progress: 0.01, speed: 5))
    }

    func testFallbackShortcutDirection() {
        XCTAssertEqual(SwipeTracking.direction(axis: .horizontal, progress: 0.5), .right)
        XCTAssertEqual(SwipeTracking.direction(axis: .horizontal, progress: -0.5), .left)
        XCTAssertEqual(SwipeTracking.direction(axis: .vertical, progress: 0.5), .up)
        XCTAssertEqual(SwipeTracking.direction(axis: .vertical, progress: -0.5), .down)
    }
}
