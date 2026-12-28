import XCTest
@testable import RevDeskCore
@testable import RevDeskHostLib

final class ITermThemeTests: XCTestCase {
    private func rgb(_ r: Int, _ g: Int, _ b: Int, space: String? = "sRGB") -> [String: Any] {
        var color: [String: Any] = ["Red Component": Double(r) / 255, "Green Component": Double(g) / 255,
                                    "Blue Component": Double(b) / 255, "Alpha Component": 1.0]
        if let space { color["Color Space"] = space }
        return color
    }

    func testSeparateColoursFollowTheAppearance() throws {
        let profile: [String: Any] = [
            "Use Separate Colors for Light and Dark Mode": true,
            "Background Color": rgb(250, 250, 250),
            "Background Color (Light)": rgb(250, 250, 250),
            "Background Color (Dark)": rgb(21, 25, 31),
            "Foreground Color (Light)": rgb(16, 16, 16),
            "Foreground Color (Dark)": rgb(220, 220, 220),
            "Ansi 2 Color": rgb(0, 194, 0),
        ]
        let dark = try XCTUnwrap(ITermTheme.theme(from: profile, dark: true)).colors
        XCTAssertEqual(dark["background"], "#15191F")
        XCTAssertEqual(dark["foreground"], "#DCDCDC")
        XCTAssertEqual(dark["color2"], "#00C200", "no variant: the one colour")
        XCTAssertNil(dark["cursor"], "missing: the tablet keeps its own")
        let light = try XCTUnwrap(ITermTheme.theme(from: profile, dark: false)).colors
        XCTAssertEqual(light["background"], "#FAFAFA")
        XCTAssertEqual(light["foreground"], "#101010")
    }

    func testOneSetOfColoursIgnoresTheVariants() throws {
        let profile: [String: Any] = [
            "Background Color": rgb(0, 0, 0),
            "Background Color (Dark)": rgb(21, 25, 31),
            "Cursor Color": rgb(255, 255, 255),
            "Ansi 15 Color": rgb(255, 255, 255),
        ]
        let colors = try XCTUnwrap(ITermTheme.theme(from: profile, dark: true)).colors
        XCTAssertEqual(colors, ["background": "#000000", "cursor": "#FFFFFF", "color15": "#FFFFFF"])
    }

    func testColourSpaces() {
        XCTAssertEqual(ITermTheme.hex(rgb(255, 255, 255, space: nil)), "#FFFFFF", "older profiles: calibrated RGB")
        XCTAssertEqual(ITermTheme.hex(rgb(0, 0, 0, space: "Calibrated")), "#000000")
        let p3Red = ITermTheme.hex(rgb(255, 0, 0, space: "P3"))
        XCTAssertNotNil(p3Red?.range(of: "^#[0-9A-F]{6}$", options: .regularExpression), "outside sRGB: clamped")
        XCTAssertNil(ITermTheme.hex(["Red Component": 1.0, "Green Component": 1.0]))
        XCTAssertNil(ITermTheme.hex("#FFFFFF"))
    }

    func testAProfileWithoutColoursGivesNoTheme() {
        XCTAssertNil(ITermTheme.theme(from: ["Name": "Default"], dark: true))
    }
}
