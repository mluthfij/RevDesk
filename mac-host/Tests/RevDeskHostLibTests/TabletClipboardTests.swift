import AppKit
import XCTest
@testable import RevDeskCore
@testable import RevDeskHostLib

/// Drives TabletClipboard the way HostSession does, on a private pasteboard: the Mac's own clipboard
/// is never touched.
final class TabletClipboardTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private var sent: [ControlFrame] = []

    override func setUp() {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("com.revdesk.tests.clipboard.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("previous Mac clipboard", forType: .string)
        sent = []
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
    }

    private func makeClipboard(enabled: Bool = true) -> TabletClipboard {
        TabletClipboard(enabled: enabled, pasteboard: pasteboard)
    }

    private func start(_ clipboard: TabletClipboard) {
        clipboard.sessionStarted { [unowned self] frame in self.sent.append(frame) }
    }

    private func statuses() throws -> [Bool] {
        try sent.map {
            XCTAssertEqual($0.type, .clipboardStatus)
            return try ClipboardStatusPayload.decode($0.payload).fromTablet
        }
    }

    func testTabletHearsTheSwitchAtOnceAndOnEveryChange() throws {
        let clipboard = makeClipboard()
        start(clipboard)
        XCTAssertEqual(try statuses(), [true])
        clipboard.setEnabled(false)
        clipboard.setEnabled(false)  // no change, no message
        clipboard.setEnabled(true)
        XCTAssertEqual(try statuses(), [true, false, true])
    }

    func testTextFromTheTabletLandsOnTheClipboard() throws {
        let clipboard = makeClipboard()
        start(clipboard)
        let text = "Copied on the tablet 👋🏽\nsecond line"
        let now = Date(timeIntervalSince1970: 1_000)
        let received = clipboard.handle(ClipboardDataPayload(text: text).encode(), now: now)
        XCTAssertEqual(received, TabletClipboard.Received(characters: text.count, date: now))
        XCTAssertEqual(pasteboard.string(forType: .string), text)
    }

    func testNothingLandsWhenTheSwitchIsOff() throws {
        let clipboard = makeClipboard(enabled: false)
        start(clipboard)
        XCTAssertEqual(try statuses(), [false])
        XCTAssertNil(clipboard.handle(ClipboardDataPayload(text: "secret").encode()))
        XCTAssertEqual(pasteboard.string(forType: .string), "previous Mac clipboard")
    }

    func testNothingLandsWithoutATabletSession() {
        let clipboard = makeClipboard()
        XCTAssertNil(clipboard.handle(ClipboardDataPayload(text: "no session").encode()))
        start(clipboard)
        clipboard.sessionEnded()
        XCTAssertNil(clipboard.handle(ClipboardDataPayload(text: "session already ended").encode()))
        XCTAssertEqual(pasteboard.string(forType: .string), "previous Mac clipboard")
    }

    func testUnknownKindsBrokenAndEmptyPayloadsAreSkipped() {
        let clipboard = makeClipboard()
        start(clipboard)
        XCTAssertNil(clipboard.handle(ClipboardDataPayload(kind: 2, content: Data([0x89, 0x50])).encode()))
        XCTAssertNil(clipboard.handle(Data([1, 0xFF, 0xFE])))
        XCTAssertNil(clipboard.handle(Data([1])))
        XCTAssertNil(clipboard.handle(Data()))
        XCTAssertEqual(pasteboard.string(forType: .string), "previous Mac clipboard")
    }
}
