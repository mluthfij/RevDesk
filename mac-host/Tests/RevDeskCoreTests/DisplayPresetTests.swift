import XCTest
@testable import RevDeskCore

final class DisplayPresetTests: XCTestCase {
    func testPresetSizesAndAuto() {
        XCTAssertNil(DisplayPreset.auto.size)
        XCTAssertEqual(DisplayPreset.hd1280x800.size?.width, 1_280)
        XCTAssertEqual(DisplayPreset.hd1280x800.size?.height, 800)
        XCTAssertEqual(DisplayPreset.fhd1920x1200.size?.width, 1_920)
        XCTAssertEqual(DisplayPreset.fhd1920x1200.size?.height, 1_200)
        XCTAssertEqual(DisplayPreset.matepad2200x1440.size?.width, 2_200)
        XCTAssertEqual(DisplayPreset.matepad2200x1440.size?.height, 1_440)
        XCTAssertEqual(DisplayPreset.qhd2560x1600.size?.width, 2_560)
        XCTAssertEqual(DisplayPreset.qhd2560x1600.size?.height, 1_600)
    }

    func testResolveClientSizeNormalizesClampsAndPreservesAspect() {
        let matepad = DisplayPreset.resolveClientSize(width: 2_200, height: 1_440)
        XCTAssertEqual(matepad.width, 2_200)
        XCTAssertEqual(matepad.height, 1_440)

        let portrait = DisplayPreset.resolveClientSize(width: 1_440, height: 2_200)
        XCTAssertEqual(portrait.width, 2_200)
        XCTAssertEqual(portrait.height, 1_440)

        let odd = DisplayPreset.resolveClientSize(width: 1_281, height: 801)
        XCTAssertEqual(odd.width, 1_280)
        XCTAssertEqual(odd.height, 800)

        let oversized = DisplayPreset.resolveClientSize(width: 2_800, height: 1_840)
        XCTAssertEqual(oversized.width, 2_434)
        XCTAssertEqual(oversized.height, 1_600)

        let tiny = DisplayPreset.resolveClientSize(width: 100, height: 50)
        XCTAssertEqual(tiny.width, 320)
        XCTAssertEqual(tiny.height, 240)

        let zero = DisplayPreset.resolveClientSize(width: 0, height: 0, fallback: (1_920, 1_200))
        XCTAssertEqual(zero.width, 1_920)
        XCTAssertEqual(zero.height, 1_200)
    }
}
