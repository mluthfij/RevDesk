import CoreGraphics
import XCTest
@testable import TabMonCore

final class DisplayArrangementTests: XCTestCase {
    private let tablet: UInt32 = 98
    private let builtin: UInt32 = 1
    private let external: UInt32 = 5

    private func classify(tablet t: DisplayFacts, main: Bool = false, _ others: [DisplayFacts]) -> DisplayArrangement {
        DisplayArrangement.classify(tablet: t, tabletIsMain: main, others: others)
    }

    func testOfflineWhileMacOSWaitsForAChoice() {
        let a = classify(tablet: DisplayFacts(id: tablet, isOnline: false), [DisplayFacts(id: builtin, isOnline: true)])
        XCTAssertEqual(a, .offline)
        XCTAssertEqual(ArrangementFix.decide(a, builtin: builtin, firstLook: true), .none)
    }

    func testExtendedLeavesEverythingAlone() {
        let a = classify(tablet: DisplayFacts(id: tablet, isOnline: true), [DisplayFacts(id: builtin, isOnline: true)])
        XCTAssertEqual(a, .extended(isMain: false))
        XCTAssertEqual(ArrangementFix.decide(a, builtin: builtin, firstLook: true), .none)
        XCTAssertEqual(a.captureSource(tablet: tablet), tablet)
    }

    func testMenuBarMovesBackToTheMacOnlyOnTheFirstLook() {
        let a = classify(tablet: DisplayFacts(id: tablet, isOnline: true), main: true, [DisplayFacts(id: builtin, isOnline: true)])
        XCTAssertEqual(a, .extended(isMain: true))
        XCTAssertEqual(ArrangementFix.decide(a, builtin: builtin, firstLook: true), .moveMenuBarToMac)
        XCTAssertEqual(ArrangementFix.decide(a, builtin: builtin, firstLook: false), .none,
                       "a menu bar the user moved to the tablet later stays there")
    }

    func testMacFollowingTheTabletIsTurnedAround() {
        // What macOS does for "share entire screen": the Mac mirrors the tablet at 1280x800.
        let a = classify(tablet: DisplayFacts(id: tablet, isOnline: true),
                         [DisplayFacts(id: builtin, isOnline: true, mirrors: tablet, isBuiltin: true)])
        XCTAssertEqual(a, .macMirrorsTablet(macDisplays: [builtin]))
        XCTAssertEqual(ArrangementFix.decide(a, builtin: builtin, firstLook: false),
                       .makeMacTheSource(source: builtin, alsoMirror: []))
        XCTAssertEqual(a.captureSource(tablet: tablet), tablet, "until it is turned around the tablet holds the picture")
    }

    func testBuiltInBecomesTheSourceWhenSeveralMacDisplaysFollow() {
        let a = classify(tablet: DisplayFacts(id: tablet, isOnline: true),
                         [DisplayFacts(id: external, isOnline: true, mirrors: tablet),
                          DisplayFacts(id: builtin, isOnline: true, mirrors: tablet, isBuiltin: true)])
        XCTAssertEqual(ArrangementFix.decide(a, builtin: builtin, firstLook: false),
                       .makeMacTheSource(source: builtin, alsoMirror: [external]))
    }

    func testMirrorOfTheMacIsKeptAndCapturedFromTheMac() {
        // Even if CoreGraphics reports the mirroring tablet as not online.
        let a = classify(tablet: DisplayFacts(id: tablet, isOnline: false, mirrors: builtin),
                         [DisplayFacts(id: builtin, isOnline: true, isBuiltin: true)])
        XCTAssertEqual(a, .mirrorOfMac(source: builtin))
        XCTAssertEqual(ArrangementFix.decide(a, builtin: builtin, firstLook: true), .none)
        XCTAssertEqual(a.captureSource(tablet: tablet), builtin)
    }

    func testMacBookScreenFitsTheTabletWithEvenSideBars() {
        let content = AspectFit.contentRect(source: CGSize(width: 1512, height: 982), canvas: CGSize(width: 1280, height: 800))
        XCTAssertEqual(content, CGRect(x: 24, y: 0, width: 1232, height: 800))
    }

    func testSameShapeFillsTheCanvas() {
        let canvas = CGSize(width: 1280, height: 800)
        XCTAssertEqual(AspectFit.contentRect(source: CGSize(width: 1280, height: 800), canvas: canvas), CGRect(origin: .zero, size: canvas))
        XCTAssertEqual(AspectFit.contentRect(source: CGSize(width: 640, height: 400), canvas: canvas), CGRect(origin: .zero, size: canvas))
        XCTAssertEqual(AspectFit.contentRect(source: CGSize(width: 1440, height: 900), canvas: canvas), CGRect(origin: .zero, size: canvas))
    }

    func testTallerScreenGetsBarsTopAndBottomOrSides() {
        let content = AspectFit.contentRect(source: CGSize(width: 1280, height: 1024), canvas: CGSize(width: 1280, height: 800))
        XCTAssertEqual(content, CGRect(x: 140, y: 0, width: 1000, height: 800))
        let wide = AspectFit.contentRect(source: CGSize(width: 3440, height: 1440), canvas: CGSize(width: 1280, height: 800))
        XCTAssertEqual(wide.width, 1280)
        XCTAssertEqual(wide.minY, (800 - wide.height) / 2, accuracy: 1)
        XCTAssertEqual(wide.minX, 0)
    }

    func testCanvasAreaIsTheDisplayWhenShapesMatch() {
        let display = CGRect(x: 1512, y: 0, width: 1280, height: 800)
        XCTAssertEqual(AspectFit.canvasArea(display: display, canvas: CGSize(width: 1280, height: 800)), display)
    }

    func testTouchesOnTheMirroredMacLandWhereTheyAreSeen() {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let canvas = CGSize(width: 1280, height: 800)
        let area = AspectFit.canvasArea(display: display, canvas: canvas)
        // The left edge of the picture (x = 24 px on the tablet) is the Mac's left edge.
        let leftEdge = InputMapping.point(x: UInt16((24.0 / 1280 * InputMapping.fullScale).rounded()), y: 0, in: area)
        XCTAssertEqual(leftEdge.x, 0, accuracy: 1)
        // The middle of the tablet is the middle of the Mac.
        let middle = InputMapping.point(x: 32_768, y: 32_768, in: area)
        XCTAssertEqual(middle.x, 756, accuracy: 1)
        XCTAssertEqual(middle.y, 491, accuracy: 1)
        // A tap on the right-hand bar stays on the Mac's right edge once clamped to the display.
        let bar = InputMapping.clamp(InputMapping.point(x: 65_535, y: 32_768, in: area), to: [display])
        XCTAssertEqual(bar.x, 1511)
    }
}
