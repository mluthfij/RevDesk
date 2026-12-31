import Foundation
import XCTest
@testable import TabMonClientKit

final class TerminalEmulatorTests: XCTestCase {
    private func feed(_ t: TerminalEmulator, _ s: String) { t.feed(Data(s.utf8)) }

    func testPlainTextAndNewlines() {
        let t = TerminalEmulator(columns: 10, rows: 3)
        feed(t, "hello\r\nworld")
        XCTAssertEqual(t.text(ofLine: 0), "hello")
        XCTAssertEqual(t.text(ofLine: 1), "world")
        XCTAssertEqual(t.cursorX, 5)
        XCTAssertEqual(t.cursorY, 1)
    }

    func testWrapAndScrollIntoScrollback() {
        let t = TerminalEmulator(columns: 4, rows: 2)
        feed(t, "abcdefgh\r\nij")
        XCTAssertEqual(t.scrollback.count, 1)
        XCTAssertEqual(t.text(ofLine: 0), "efgh")
        XCTAssertEqual(t.text(ofLine: 1), "ij")
    }

    func testCursorMovesAndErase() {
        let t = TerminalEmulator(columns: 10, rows: 3)
        feed(t, "0123456789\u{1B}[1;3H\u{1B}[K")
        XCTAssertEqual(t.text(ofLine: 0), "01")
        feed(t, "\u{1B}[2J\u{1B}[H")
        XCTAssertEqual(t.text(ofLine: 0), "")
        XCTAssertEqual(t.cursorX, 0)
    }

    func testColours() {
        let t = TerminalEmulator(columns: 10, rows: 2)
        feed(t, "\u{1B}[1;31mA\u{1B}[38;5;200mB\u{1B}[48;2;1;2;3mC\u{1B}[0mD")
        let line = t.line(0)
        XCTAssertEqual(line[0].attributes.foreground, .indexed(1))
        XCTAssertTrue(line[0].attributes.bold)
        XCTAssertEqual(line[1].attributes.foreground, .indexed(200))
        XCTAssertEqual(line[2].attributes.background, .rgb(1, 2, 3))
        XCTAssertEqual(line[3].attributes, TerminalAttributes())
    }

    func testAlternateScreenKeepsMainScreen() {
        let t = TerminalEmulator(columns: 10, rows: 2)
        feed(t, "shell$")
        feed(t, "\u{1B}[?1049hvim")
        XCTAssertTrue(t.usingAlternateScreen)
        XCTAssertEqual(t.text(ofLine: 0), "vim")
        feed(t, "\u{1B}[?1049l")
        XCTAssertEqual(t.text(ofLine: 0), "shell$")
        XCTAssertEqual(t.cursorX, 6)
    }

    func testCursorReport() {
        let t = TerminalEmulator(columns: 10, rows: 5)
        var reply = Data()
        t.onResponse = { reply.append($0) }
        feed(t, "\u{1B}[3;4H\u{1B}[6n")
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), "\u{1B}[3;4R")
    }

    func testUtf8SplitAcrossChunksAndWideCharacters() {
        let t = TerminalEmulator(columns: 10, rows: 2)
        let bytes = Array("é漢".utf8)
        t.feed(Data(bytes[0..<1]))
        t.feed(Data(bytes[1...]))
        XCTAssertEqual(t.line(0)[0].text, "é")
        XCTAssertEqual(t.line(0)[1].text, "漢")
        XCTAssertEqual(t.line(0)[2].text, "")
        XCTAssertEqual(t.cursorX, 3)
    }

    func testScrollRegion() {
        let t = TerminalEmulator(columns: 5, rows: 4)
        feed(t, "a\r\nb\r\nc\r\nd\u{1B}[2;3r\u{1B}[3;1H\n")
        XCTAssertEqual(t.text(ofLine: 0), "a")
        XCTAssertEqual(t.text(ofLine: 1), "c")
        XCTAssertEqual(t.text(ofLine: 2), "")
        XCTAssertEqual(t.text(ofLine: 3), "d")
    }

    func testApplicationCursorKeys() {
        let t = TerminalEmulator()
        XCTAssertEqual(t.bytes(for: .up), Data("\u{1B}[A".utf8))
        feed(t, "\u{1B}[?1h")
        XCTAssertEqual(t.bytes(for: .up), Data("\u{1B}OA".utf8))
    }

    func testResizeKeepsCursorLine() {
        let t = TerminalEmulator(columns: 10, rows: 5)
        feed(t, "1\r\n2\r\n3\r\n4\r\n5")
        t.resize(columns: 8, rows: 3)
        XCTAssertEqual(t.text(ofLine: 2), "5")
        XCTAssertEqual(t.cursorY, 2)
    }
}
