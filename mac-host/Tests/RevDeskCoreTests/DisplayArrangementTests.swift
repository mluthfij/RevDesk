import CoreGraphics
import XCTest
@testable import RevDeskCore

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

    func testMacBookScreenIsNotTheTabletsShape() {
        XCTAssertFalse(AspectRatio.matches(CGSize(width: 1512, height: 982), CGSize(width: 1280, height: 800)))
        XCTAssertFalse(AspectRatio.matches(CGSize(width: 1280, height: 1024), CGSize(width: 1280, height: 800)))
    }

    func testSameShapeMatchesDespiteRounding() {
        let frame = CGSize(width: 1280, height: 800)
        XCTAssertTrue(AspectRatio.matches(CGSize(width: 1280, height: 800), frame))
        XCTAssertTrue(AspectRatio.matches(CGSize(width: 640, height: 400), frame))
        XCTAssertTrue(AspectRatio.matches(CGSize(width: 1440, height: 900), frame))
        XCTAssertTrue(AspectRatio.matches(CGSize(width: 1279, height: 800), frame))
        XCTAssertTrue(AspectRatio.matches(.zero, frame))
    }

    func testTouchesOnTheStretchedMacLandWhereTheyAreSeen() {
        // The Mac's picture fills the whole tablet, so the tablet's edges are the Mac's edges.
        let mac = CGRect(x: 0, y: 0, width: 1512, height: 982)
        XCTAssertEqual(InputMapping.point(x: 0, y: 0, in: mac), CGPoint(x: 0, y: 0))
        let middle = InputMapping.point(x: 32_768, y: 32_768, in: mac)
        XCTAssertEqual(middle.x, 756, accuracy: 1)
        XCTAssertEqual(middle.y, 491, accuracy: 1)
        XCTAssertEqual(InputMapping.point(x: 65_535, y: 65_535, in: mac), CGPoint(x: 1511, y: 981))
    }
}
