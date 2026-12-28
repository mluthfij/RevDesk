import CoreGraphics
import XCTest
@testable import RevDeskCore

final class SpaceSlideDetectorTests: XCTestCase {
    // The layout measured on macOS 27: the laptop at the origin, the tablet's display to its right.
    let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let tablet = CGRect(x: 1512, y: 0, width: 1280, height: 800)
    let desktopLayer = -2_147_483_622

    func testLaptopSlideIsSeen() {
        // Mid-slide, as the window list reported it: the laptop's Spaces 1576 pt apart.
        let windows = [
            SpaceSlideDetector.Window(layer: desktopLayer, bounds: CGRect(x: 47, y: 0, width: 1512, height: 982)),
            SpaceSlideDetector.Window(layer: desktopLayer, bounds: CGRect(x: 1623, y: 0, width: 1512, height: 982)),
            SpaceSlideDetector.Window(layer: 0, bounds: CGRect(x: 1623, y: 33, width: 1512, height: 949)),
        ]
        XCTAssertTrue(SpaceSlideDetector.otherDisplaySliding(windows: windows, displays: [laptop, tablet], own: tablet))
    }

    func testRestingDesktopsAreNotASlide() {
        let windows = [
            SpaceSlideDetector.Window(layer: desktopLayer, bounds: laptop),
            SpaceSlideDetector.Window(layer: desktopLayer, bounds: tablet),
            // An ordinary window the laptop's size, moved onto the tablet: not a desktop picture.
            SpaceSlideDetector.Window(layer: 0, bounds: CGRect(x: 1600, y: 20, width: 1512, height: 982)),
        ]
        XCTAssertFalse(SpaceSlideDetector.otherDisplaySliding(windows: windows, displays: [laptop, tablet], own: tablet))
    }

    func testOwnSlideStaysLive() {
        // Our own display sliding (a swipe on the tablet) must not count.
        let windows = [
            SpaceSlideDetector.Window(layer: desktopLayer, bounds: CGRect(x: 1900, y: 0, width: 1280, height: 800)),
        ]
        XCTAssertFalse(SpaceSlideDetector.otherDisplaySliding(windows: windows, displays: [laptop, tablet], own: tablet))
        // Two displays the same size: ambiguous, so never held.
        let twin = CGRect(x: -1280, y: 0, width: 1280, height: 800)
        let moving = [SpaceSlideDetector.Window(layer: desktopLayer, bounds: CGRect(x: 1000, y: 0, width: 1280, height: 800))]
        XCTAssertFalse(SpaceSlideDetector.otherDisplaySliding(windows: moving, displays: [twin, tablet], own: tablet))
    }

    func testSlideAwayFromUsIsIgnored() {
        // A slide that does not cross our display paints nothing on it.
        let windows = [
            SpaceSlideDetector.Window(layer: desktopLayer, bounds: CGRect(x: -800, y: 0, width: 1512, height: 982)),
        ]
        XCTAssertFalse(SpaceSlideDetector.otherDisplaySliding(windows: windows, displays: [laptop, tablet], own: tablet))
    }
}
