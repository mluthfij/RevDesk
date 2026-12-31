import Foundation

/// A colour as the shell asked for it; the view turns it into pixels with its theme.
public enum TerminalColor: Equatable, Sendable {
    case `default`
    case indexed(UInt8)
    case rgb(UInt8, UInt8, UInt8)
}

public struct TerminalAttributes: Equatable, Sendable {
    public var foreground: TerminalColor = .default
    public var background: TerminalColor = .default
    public var bold = false
    public var dim = false
    public var italic = false
    public var underline = false
    public var inverse = false
    public var strikethrough = false

    public init() {}
}

public struct TerminalCell: Equatable, Sendable {
    /// What the cell shows: one character with its combining marks, "" for the right half of a
    /// wide character, " " when blank.
    public var text: String
    public var attributes: TerminalAttributes

    public static let blank = TerminalCell(text: " ", attributes: TerminalAttributes())

    public init(text: String, attributes: TerminalAttributes) {
        self.text = text
        self.attributes = attributes
    }
}

/// A small xterm-compatible terminal: enough for zsh, vim, less, htop and git. Feed it what the
/// shell printed; read `line(_:)` to draw. Not thread-safe: use it from one thread.
public final class TerminalEmulator {
    public private(set) var columns: Int
    public private(set) var rows: Int
    public private(set) var cursorX = 0
    public private(set) var cursorY = 0
    public private(set) var cursorVisible = true
    public private(set) var applicationCursorKeys = false
    public private(set) var bracketedPaste = false
    public private(set) var usingAlternateScreen = false
    public private(set) var title = ""
    /// Lines that scrolled off the top of the main screen, oldest first.
    public private(set) var scrollback: [[TerminalCell]] = []
    public static let maxScrollback = 2_000

    /// Replies the terminal owes the shell (cursor position reports, device attributes).
    public var onResponse: ((Data) -> Void)?

    private var screen: [[TerminalCell]]
    private var otherScreen: [[TerminalCell]]
    private var attributes = TerminalAttributes()
    private var scrollTop = 0
    private var scrollBottom: Int
    private var pendingWrap = false
    private var autowrap = true
    private var insertMode = false
    private var originMode = false
    private var lineDrawing = false
    private var saved = SavedCursor()
    private var lastPrinted: String?

    private struct SavedCursor {
        var x = 0, y = 0
        var attributes = TerminalAttributes()
        var lineDrawing = false
        var originMode = false
    }

    // Parser.
    private enum State { case ground, escape, escapeIntermediate(UInt8), csi, osc, oscEscape, dcs, dcsEscape }
    private var state = State.ground
    private var csiParams = ""
    private var csiPrivate: UInt8 = 0
    private var csiIntermediate: UInt8 = 0
    private var oscText: [UInt8] = []
    private var utf8: [UInt8] = []
    private var utf8Needed = 0

    public init(columns: Int = 80, rows: Int = 24) {
        self.columns = max(2, columns)
        self.rows = max(2, rows)
        screen = Self.blankScreen(self.columns, self.rows)
        otherScreen = Self.blankScreen(self.columns, self.rows)
        scrollBottom = self.rows - 1
    }

    /// One visible row, top = 0; with `scrollOffset` > 0 the view looks back into the scrollback.
    public func line(_ y: Int, scrollOffset: Int = 0) -> [TerminalCell] {
        let offset = usingAlternateScreen ? 0 : min(scrollOffset, scrollback.count)
        let index = y - offset
        if index >= 0 { return index < screen.count ? screen[index] : [] }
        let back = scrollback.count + index
        return back >= 0 ? scrollback[back] : []
    }

    /// Visible screen text (for "Copy Screen").
    public func screenText(scrollOffset: Int = 0) -> String {
        let lines = (0..<rows).map { y -> String in
            let row = line(y, scrollOffset: scrollOffset)
            let joined = row.map(\.text).joined()
            return joined.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func reset() {
        screen = Self.blankScreen(columns, rows)
        otherScreen = Self.blankScreen(columns, rows)
        scrollback.removeAll()
        attributes = TerminalAttributes()
        cursorX = 0
        cursorY = 0
        cursorVisible = true
        applicationCursorKeys = false
        bracketedPaste = false
        usingAlternateScreen = false
        scrollTop = 0
        scrollBottom = rows - 1
        pendingWrap = false
        autowrap = true
        insertMode = false
        originMode = false
        lineDrawing = false
        state = .ground
    }

    public func resize(columns newColumns: Int, rows newRows: Int) {
        let c = max(2, newColumns), r = max(2, newRows)
        guard c != columns || r != rows else { return }
        func fit(_ grid: [[TerminalCell]], keepBottom: Bool) -> [[TerminalCell]] {
            var g = grid.map { row -> [TerminalCell] in
                row.count >= c ? Array(row.prefix(c)) : row + Array(repeating: .blank, count: c - row.count)
            }
            if g.count > r {
                let extra = g.count - r
                if keepBottom {
                    if !usingAlternateScreen { scrollback.append(contentsOf: g.prefix(extra)) }
                    g.removeFirst(extra)
                } else {
                    g.removeLast(extra)
                }
            } else if g.count < r {
                g += Self.blankScreen(c, r - g.count)
            }
            return g
        }
        // Keep the cursor's line on screen: drop lines from the top only as far as needed.
        let dropTop = max(0, cursorY - (r - 1))
        if dropTop > 0 {
            if !usingAlternateScreen { scrollback.append(contentsOf: screen.prefix(dropTop)) }
            screen.removeFirst(dropTop)
            cursorY -= dropTop
        }
        screen = fit(screen, keepBottom: false)
        otherScreen = fit(otherScreen, keepBottom: false)
        trimScrollback()
        columns = c
        rows = r
        scrollTop = 0
        scrollBottom = r - 1
        cursorX = min(cursorX, c - 1)
        cursorY = min(cursorY, r - 1)
        pendingWrap = false
    }

    // MARK: - Keys

    public enum Key: Sendable {
        case up, down, left, right, home, end, pageUp, pageDown, insert, delete, escape, tab, backTab, enter, backspace
        case function(Int)
    }

    /// The bytes a key sends, honouring application cursor mode.
    public func bytes(for key: Key) -> Data {
        let cursor = applicationCursorKeys ? "\u{1B}O" : "\u{1B}["
        let text: String
        switch key {
        case .up: text = cursor + "A"
        case .down: text = cursor + "B"
        case .right: text = cursor + "C"
        case .left: text = cursor + "D"
        case .home: text = cursor + "H"
        case .end: text = cursor + "F"
        case .pageUp: text = "\u{1B}[5~"
        case .pageDown: text = "\u{1B}[6~"
        case .insert: text = "\u{1B}[2~"
        case .delete: text = "\u{1B}[3~"
        case .escape: text = "\u{1B}"
        case .tab: text = "\t"
        case .backTab: text = "\u{1B}[Z"
        case .enter: text = "\r"
        case .backspace: text = "\u{7F}"
        case .function(let n):
            let codes = [1: "\u{1B}OP", 2: "\u{1B}OQ", 3: "\u{1B}OR", 4: "\u{1B}OS", 5: "\u{1B}[15~", 6: "\u{1B}[17~",
                         7: "\u{1B}[18~", 8: "\u{1B}[19~", 9: "\u{1B}[20~", 10: "\u{1B}[21~", 11: "\u{1B}[23~", 12: "\u{1B}[24~"]
            text = codes[n] ?? ""
        }
        return Data(text.utf8)
    }

    /// Pasted text, wrapped when the shell asked for bracketed paste.
    public func paste(_ text: String) -> Data {
        let body = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        return Data((bracketedPaste ? "\u{1B}[200~" + body + "\u{1B}[201~" : body).utf8)
    }

    // MARK: - Feeding

    public func feed(_ data: Data) {
        for byte in data { feed(byte) }
    }

    private func feed(_ b: UInt8) {
        switch state {
        case .ground:
            ground(b)
        case .escape:
            escape(b)
        case .escapeIntermediate(let intermediate):
            state = .ground
            if intermediate == 0x28 {  // ESC ( designates G0
                lineDrawing = b == 0x30
            } else if intermediate == 0x23 && b == 0x38 {  // DECALN: fill with E
                for y in 0..<rows { screen[y] = Array(repeating: TerminalCell(text: "E", attributes: TerminalAttributes()), count: columns) }
            }
        case .csi:
            if b >= 0x30 && b <= 0x3F {
                if (b == 0x3F || b == 0x3E || b == 0x3D || b == 0x3C) && csiParams.isEmpty && csiPrivate == 0 {
                    csiPrivate = b
                } else {
                    csiParams.append(Character(UnicodeScalar(b)))
                }
            } else if b >= 0x20 && b <= 0x2F {
                csiIntermediate = b
            } else if b >= 0x40 && b <= 0x7E {
                state = .ground
                csi(final: b)
            } else if b == 0x1B {
                state = .escape
            } else if b < 0x20 {
                control(b)
            } else {
                state = .ground
            }
        case .osc:
            if b == 0x07 {
                finishOsc()
            } else if b == 0x1B {
                state = .oscEscape
            } else if oscText.count < 4_096 {
                oscText.append(b)
            }
        case .oscEscape:
            if b == 0x5C { finishOsc() } else { state = .osc }
        case .dcs:
            if b == 0x1B { state = .dcsEscape }
        case .dcsEscape:
            state = b == 0x5C ? .ground : .dcs
        }
    }

    private func ground(_ b: UInt8) {
        if utf8Needed > 0 {
            if b & 0xC0 == 0x80 {
                utf8.append(b)
                utf8Needed -= 1
                if utf8Needed == 0 {
                    let text = String(decoding: utf8, as: UTF8.self)
                    utf8.removeAll()
                    text.unicodeScalars.forEach(put)
                }
                return
            }
            utf8.removeAll()
            utf8Needed = 0
            put(UnicodeScalar(0xFFFD)!)
        }
        switch b {
        case 0x1B: state = .escape
        case 0x00..<0x20, 0x7F: control(b)
        case 0x20..<0x7F: put(UnicodeScalar(b))
        case 0xC2...0xDF: utf8 = [b]; utf8Needed = 1
        case 0xE0...0xEF: utf8 = [b]; utf8Needed = 2
        case 0xF0...0xF4: utf8 = [b]; utf8Needed = 3
        default: put(UnicodeScalar(0xFFFD)!)
        }
    }

    private func control(_ b: UInt8) {
        switch b {
        case 0x07: break  // bell
        case 0x08:  // backspace
            if cursorX > 0 { cursorX -= 1 }
            pendingWrap = false
        case 0x09:  // tab
            cursorX = min(columns - 1, (cursorX / 8 + 1) * 8)
            pendingWrap = false
        case 0x0A, 0x0B, 0x0C: lineFeed()
        case 0x0D:
            cursorX = 0
            pendingWrap = false
        case 0x0E: lineDrawing = true   // SO
        case 0x0F: lineDrawing = false  // SI
        default: break
        }
    }

    private func escape(_ b: UInt8) {
        state = .ground
        switch b {
        case 0x5B:  // [
            state = .csi
            csiParams = ""
            csiPrivate = 0
            csiIntermediate = 0
        case 0x5D:  // ]
            state = .osc
            oscText.removeAll()
        case 0x50: state = .dcs  // P
        case 0x28, 0x29, 0x2A, 0x2B, 0x23: state = .escapeIntermediate(b)
        case 0x37: saveCursor()
        case 0x38: restoreCursor()
        case 0x44: lineFeed()  // IND
        case 0x45:  // NEL
            cursorX = 0
            lineFeed()
        case 0x4D: reverseIndex()  // RI
        case 0x63: reset()  // RIS
        default: break  // ESC = / ESC > and others: nothing to show
        }
    }

    private func finishOsc() {
        state = .ground
        let text = String(decoding: oscText, as: UTF8.self)
        if let semicolon = text.firstIndex(of: ";") {
            let code = text[..<semicolon]
            if code == "0" || code == "2" { title = String(text[text.index(after: semicolon)...]) }
        }
    }

    // MARK: - Printing

    private static let lineDrawingMap: [UnicodeScalar: String] = [
        "j": "┘", "k": "┐", "l": "┌", "m": "└", "n": "┼", "q": "─", "t": "├", "u": "┤", "v": "┴", "w": "┬", "x": "│",
        "a": "▒", "`": "◆", "f": "°", "g": "±", "o": "⎺", "s": "⎽", "y": "≤", "z": "≥", "~": "·", "0": "█",
    ]

    private func put(_ scalar: UnicodeScalar) {
        if Self.isCombining(scalar) {
            // Joins the character before it.
            var x = pendingWrap ? cursorX : cursorX - 1
            if x >= 0, x < columns, screen[cursorY][x].text.isEmpty, x > 0 { x -= 1 }
            if x >= 0 && x < columns { screen[cursorY][x].text.unicodeScalars.append(scalar) }
            return
        }
        var text = String(scalar)
        if lineDrawing, let mapped = Self.lineDrawingMap[scalar] { text = mapped }
        let width = Self.isWide(scalar) ? 2 : 1
        if pendingWrap {
            if autowrap {
                cursorX = 0
                lineFeed()
            }
            pendingWrap = false
        }
        if width == 2 && cursorX == columns - 1 {
            if autowrap {
                screen[cursorY][cursorX] = TerminalCell(text: " ", attributes: attributes)
                cursorX = 0
                lineFeed()
            } else {
                return
            }
        }
        if insertMode {
            screen[cursorY].insert(contentsOf: Array(repeating: TerminalCell.blank, count: width), at: cursorX)
            screen[cursorY].removeLast(width)
        }
        screen[cursorY][cursorX] = TerminalCell(text: text, attributes: attributes)
        if width == 2 { screen[cursorY][cursorX + 1] = TerminalCell(text: "", attributes: attributes) }
        lastPrinted = text
        if cursorX + width >= columns {
            cursorX = columns - 1
            pendingWrap = true
        } else {
            cursorX += width
        }
    }

    static func isCombining(_ s: UnicodeScalar) -> Bool {
        switch s.value {
        case 0x0300...0x036F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F, 0x200D, 0xFE00...0xFE0F:
            return true
        default:
            return false
        }
    }

    static func isWide(_ s: UnicodeScalar) -> Bool {
        switch s.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
             0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6,
             0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x1FA70...0x1FAFF, 0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    // MARK: - Movement and scrolling

    private func lineFeed() {
        pendingWrap = false
        if cursorY == scrollBottom {
            scrollUp(1)
        } else if cursorY < rows - 1 {
            cursorY += 1
        }
    }

    private func reverseIndex() {
        pendingWrap = false
        if cursorY == scrollTop { scrollDown(1) } else if cursorY > 0 { cursorY -= 1 }
    }

    private func scrollUp(_ n: Int) {
        let count = min(n, scrollBottom - scrollTop + 1)
        guard count > 0 else { return }
        for _ in 0..<count {
            let line = screen.remove(at: scrollTop)
            if scrollTop == 0 && !usingAlternateScreen { scrollback.append(line) }
            screen.insert(blankLine(), at: scrollBottom)
        }
        trimScrollback()
    }

    private func scrollDown(_ n: Int) {
        let count = min(n, scrollBottom - scrollTop + 1)
        guard count > 0 else { return }
        for _ in 0..<count {
            screen.remove(at: scrollBottom)
            screen.insert(blankLine(), at: scrollTop)
        }
    }

    private func trimScrollback() {
        if scrollback.count > Self.maxScrollback { scrollback.removeFirst(scrollback.count - Self.maxScrollback) }
    }

    /// A blank line in the current background colour (as xterm erases).
    private func blankLine() -> [TerminalCell] { Array(repeating: erased, count: columns) }

    private var erased: TerminalCell {
        var a = TerminalAttributes()
        a.background = attributes.background
        return TerminalCell(text: " ", attributes: a)
    }

    private func moveTo(x: Int, y: Int) {
        let top = originMode ? scrollTop : 0
        let bottom = originMode ? scrollBottom : rows - 1
        cursorX = max(0, min(columns - 1, x))
        cursorY = max(top, min(bottom, y + top))
        pendingWrap = false
    }

    private func saveCursor() {
        saved = SavedCursor(x: cursorX, y: cursorY, attributes: attributes, lineDrawing: lineDrawing, originMode: originMode)
    }

    private func restoreCursor() {
        cursorX = min(saved.x, columns - 1)
        cursorY = min(saved.y, rows - 1)
        attributes = saved.attributes
        lineDrawing = saved.lineDrawing
        originMode = saved.originMode
        pendingWrap = false
    }

    // MARK: - CSI

    private func params(_ defaultValue: Int = 0) -> [Int] {
        let parts = csiParams.split(separator: ";", omittingEmptySubsequences: false)
        if parts.isEmpty { return [defaultValue] }
        return parts.map { part in
            let main = part.split(separator: ":").first.map(String.init) ?? ""
            return Int(main) ?? defaultValue
        }
    }

    private func param(_ i: Int, _ defaultValue: Int) -> Int {
        let p = params(0)
        guard i < p.count, p[i] != 0 else { return defaultValue }
        return p[i]
    }

    private func csi(final: UInt8) {
        if csiPrivate == 0x3F {
            if final == 0x68 || final == 0x6C { setPrivateModes(params(), on: final == 0x68) }
            return
        }
        if csiPrivate == 0x3E {
            if final == 0x63 { onResponse?(Data("\u{1B}[>0;0;0c".utf8)) }  // secondary device attributes
            return
        }
        if csiPrivate != 0 || csiIntermediate != 0 { return }
        switch final {
        case 0x40: insertCharacters(param(0, 1))  // @
        case 0x41: moveTo(x: cursorX, y: cursorY - (originMode ? scrollTop : 0) - param(0, 1))  // A
        case 0x42, 0x65: moveTo(x: cursorX, y: cursorY - (originMode ? scrollTop : 0) + param(0, 1))  // B, e
        case 0x43, 0x61: moveTo(x: cursorX + param(0, 1), y: cursorY - (originMode ? scrollTop : 0))  // C, a
        case 0x44: moveTo(x: cursorX - param(0, 1), y: cursorY - (originMode ? scrollTop : 0))  // D
        case 0x45: moveTo(x: 0, y: cursorY - (originMode ? scrollTop : 0) + param(0, 1))  // E
        case 0x46: moveTo(x: 0, y: cursorY - (originMode ? scrollTop : 0) - param(0, 1))  // F
        case 0x47, 0x60: moveTo(x: param(0, 1) - 1, y: cursorY - (originMode ? scrollTop : 0))  // G, `
        case 0x48, 0x66: moveTo(x: param(1, 1) - 1, y: param(0, 1) - 1)  // H, f
        case 0x49: for _ in 0..<param(0, 1) { control(0x09) }  // I
        case 0x4A: eraseInDisplay(params()[0])  // J
        case 0x4B: eraseInLine(params()[0])  // K
        case 0x4C: insertLines(param(0, 1))  // L
        case 0x4D: deleteLines(param(0, 1))  // M
        case 0x50: deleteCharacters(param(0, 1))  // P
        case 0x53: scrollUp(param(0, 1))  // S
        case 0x54: scrollDown(param(0, 1))  // T
        case 0x58:  // X
            let n = min(param(0, 1), columns - cursorX)
            for i in 0..<n { screen[cursorY][cursorX + i] = erased }
        case 0x5A:  // Z: back tab
            cursorX = max(0, ((cursorX - 1) / 8) * 8)
        case 0x62:  // b: repeat
            if let last = lastPrinted { for _ in 0..<min(param(0, 1), 1_000) { last.unicodeScalars.forEach(put) } }
        case 0x63: onResponse?(Data("\u{1B}[?1;2c".utf8))  // c: device attributes
        case 0x64: moveTo(x: cursorX, y: param(0, 1) - 1)  // d
        case 0x68, 0x6C: if params().contains(4) { insertMode = final == 0x68 }  // h, l
        case 0x6D: selectGraphicRendition()  // m
        case 0x6E:  // n
            switch params()[0] {
            case 5: onResponse?(Data("\u{1B}[0n".utf8))
            case 6:
                let y = cursorY - (originMode ? scrollTop : 0) + 1
                onResponse?(Data("\u{1B}[\(y);\(cursorX + 1)R".utf8))
            default: break
            }
        case 0x72:  // r: scroll region
            let top = param(0, 1) - 1, bottom = param(1, rows) - 1
            if top < bottom && bottom < rows {
                scrollTop = max(0, top)
                scrollBottom = bottom
                moveTo(x: 0, y: 0)
            }
        case 0x73: saveCursor()  // s
        case 0x75: restoreCursor()  // u
        default: break
        }
    }

    private func setPrivateModes(_ modes: [Int], on: Bool) {
        for mode in modes {
            switch mode {
            case 1: applicationCursorKeys = on
            case 6:
                originMode = on
                moveTo(x: 0, y: 0)
            case 7: autowrap = on
            case 25: cursorVisible = on
            case 47, 1047: switchScreen(alternate: on, clear: mode == 1047 && !on)
            case 1048: on ? saveCursor() : restoreCursor()
            case 1049:
                if on {
                    saveCursor()
                    switchScreen(alternate: true, clear: false)
                    screen = Self.blankScreen(columns, rows)
                    moveTo(x: 0, y: 0)
                } else {
                    switchScreen(alternate: false, clear: false)
                    restoreCursor()
                }
            case 2004: bracketedPaste = on
            default: break
            }
        }
    }

    private func switchScreen(alternate: Bool, clear: Bool) {
        guard alternate != usingAlternateScreen else { return }
        if clear && usingAlternateScreen { screen = Self.blankScreen(columns, rows) }
        swap(&screen, &otherScreen)
        usingAlternateScreen = alternate
        scrollTop = 0
        scrollBottom = rows - 1
    }

    private func eraseInDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseInLine(0)
            if cursorY + 1 < rows { for y in (cursorY + 1)..<rows { screen[y] = blankLine() } }
        case 1:
            eraseInLine(1)
            for y in 0..<cursorY { screen[y] = blankLine() }
        case 2, 3:
            if mode == 3 { scrollback.removeAll() }
            for y in 0..<rows { screen[y] = blankLine() }
        default: break
        }
    }

    private func eraseInLine(_ mode: Int) {
        let range: Range<Int>
        switch mode {
        case 0: range = cursorX..<columns
        case 1: range = 0..<min(columns, cursorX + 1)
        case 2: range = 0..<columns
        default: return
        }
        for x in range { screen[cursorY][x] = erased }
        pendingWrap = false
    }

    private func insertLines(_ n: Int) {
        guard cursorY >= scrollTop && cursorY <= scrollBottom else { return }
        for _ in 0..<min(n, scrollBottom - cursorY + 1) {
            screen.remove(at: scrollBottom)
            screen.insert(blankLine(), at: cursorY)
        }
        cursorX = 0
    }

    private func deleteLines(_ n: Int) {
        guard cursorY >= scrollTop && cursorY <= scrollBottom else { return }
        for _ in 0..<min(n, scrollBottom - cursorY + 1) {
            screen.remove(at: cursorY)
            screen.insert(blankLine(), at: scrollBottom)
        }
        cursorX = 0
    }

    private func insertCharacters(_ n: Int) {
        let count = min(n, columns - cursorX)
        screen[cursorY].insert(contentsOf: Array(repeating: erased, count: count), at: cursorX)
        screen[cursorY].removeLast(count)
    }

    private func deleteCharacters(_ n: Int) {
        let count = min(n, columns - cursorX)
        screen[cursorY].removeSubrange(cursorX..<(cursorX + count))
        screen[cursorY].append(contentsOf: Array(repeating: erased, count: count))
    }

    private func selectGraphicRendition() {
        let p = params()
        var i = 0
        while i < p.count {
            let code = p[i]
            switch code {
            case 0: attributes = TerminalAttributes()
            case 1: attributes.bold = true
            case 2: attributes.dim = true
            case 3: attributes.italic = true
            case 4: attributes.underline = true
            case 7: attributes.inverse = true
            case 9: attributes.strikethrough = true
            case 21, 22:
                attributes.bold = false
                attributes.dim = false
            case 23: attributes.italic = false
            case 24: attributes.underline = false
            case 27: attributes.inverse = false
            case 29: attributes.strikethrough = false
            case 30...37: attributes.foreground = .indexed(UInt8(code - 30))
            case 39: attributes.foreground = .default
            case 40...47: attributes.background = .indexed(UInt8(code - 40))
            case 49: attributes.background = .default
            case 90...97: attributes.foreground = .indexed(UInt8(code - 90 + 8))
            case 100...107: attributes.background = .indexed(UInt8(code - 100 + 8))
            case 38, 48:
                var color: TerminalColor?
                if i + 2 < p.count, p[i + 1] == 5 {
                    color = .indexed(UInt8(clamping: p[i + 2]))
                    i += 2
                } else if i + 4 < p.count, p[i + 1] == 2 {
                    color = .rgb(UInt8(clamping: p[i + 2]), UInt8(clamping: p[i + 3]), UInt8(clamping: p[i + 4]))
                    i += 4
                }
                if let color {
                    if code == 38 { attributes.foreground = color } else { attributes.background = color }
                }
            default: break
            }
            i += 1
        }
    }

    private static func blankScreen(_ columns: Int, _ rows: Int) -> [[TerminalCell]] {
        Array(repeating: Array(repeating: TerminalCell.blank, count: columns), count: rows)
    }

    /// The text of a visible row with trailing blanks removed (tests, copy).
    public func text(ofLine y: Int) -> String {
        var s = line(y).map(\.text).joined()
        while s.hasSuffix(" ") { s.removeLast() }
        return s
    }
}
