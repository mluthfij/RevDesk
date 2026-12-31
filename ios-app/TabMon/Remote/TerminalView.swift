import SwiftUI
import TabMonClientKit
import UIKit

/// Colours for the terminal, from the host's iTerm2 profile when sent (`remoteStatus` theme).
struct TerminalPalette {
    var foreground: UIColor
    var background: UIColor
    var cursor: UIColor
    var ansi: [UIColor]

    static let defaultAnsi: [String] = [
        "#000000", "#C91B00", "#00C200", "#C7C400", "#0225C7", "#CA30C7", "#00C5C7", "#C7C7C7",
        "#686868", "#FF6E67", "#5FFA68", "#FFFC67", "#6871FF", "#FF77FF", "#60FDFF", "#FFFFFF",
    ]

    init(theme: [String: String]) {
        foreground = UIColor(hex: theme["foreground"]) ?? UIColor(white: 0.86, alpha: 1)
        background = UIColor(hex: theme["background"]) ?? UIColor(red: 0.08, green: 0.1, blue: 0.12, alpha: 1)
        cursor = UIColor(hex: theme["cursor"]) ?? foreground
        ansi = (0..<16).map { UIColor(hex: theme["color\($0)"]) ?? UIColor(hex: Self.defaultAnsi[$0])! }
    }

    func color(_ c: TerminalColor, isForeground: Bool, bold: Bool) -> UIColor {
        switch c {
        case .default: return isForeground ? foreground : background
        case .indexed(let i):
            if i < 16 { return ansi[Int(bold && isForeground && i < 8 ? i + 8 : i)] }
            if i < 232 {
                let n = Int(i) - 16
                let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
                return UIColor(red: levels[n / 36] / 255, green: levels[(n / 6) % 6] / 255, blue: levels[n % 6] / 255, alpha: 1)
            }
            let gray = CGFloat(8 + (Int(i) - 232) * 10) / 255
            return UIColor(white: gray, alpha: 1)
        case .rgb(let r, let g, let b):
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
    }
}

extension UIColor {
    convenience init?(hex: String?) {
        guard var s = hex?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

/// Draws a `RemoteTerminal` pane and handles typing, alternate-screen arrow drag, mouse wheel,
/// pinch-to-resize font, sticky Ctrl/Alt latches, and iTerm2-style pane/window shortcuts.
final class TerminalUIView: UIView, UIKeyInput, UITextInputTraits {
    var terminal: RemoteTerminal? {
        didSet {
            oldValue?.onChange = nil
            terminal?.onChange = { [weak self] in self?.setNeedsDisplay() }
            scrollOffset = 0
            setNeedsLayout()
            setNeedsDisplay()
        }
    }
    var palette = TerminalPalette(theme: [:]) {
        didSet {
            backgroundColor = palette.background
            setNeedsDisplay()
        }
    }
    var fontSize: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 14 : 12 {
        didSet {
            guard abs(oldValue - fontSize) > 0.1 else { return }
            font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            boldFont = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
            cellWidth = ("M" as NSString).size(withAttributes: [.font: font]).width
            cellHeight = ceil(font.lineHeight)
            setNeedsLayout()
            setNeedsDisplay()
        }
    }
    var onActivate: (() -> Void)?
    var onPinchFont: ((CGFloat) -> Void)?
    var onShortcut: ((UIKeyboardHIDUsage, Bool) -> Bool)?

    private var font = UIFont.monospacedSystemFont(ofSize: UIDevice.current.userInterfaceIdiom == .pad ? 14 : 12, weight: .regular)
    private lazy var boldFont = UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold)
    private lazy var cellWidth = ("M" as NSString).size(withAttributes: [.font: font]).width
    private lazy var cellHeight = ceil(font.lineHeight)
    private var scrollOffset = 0
    private var panStartOffset = 0
    private var altDragRemainder: CGFloat = 0
    private var wheelLastY: CGFloat = 0
    private var pinchAccum: CGFloat = 1
    var lastKeyboardToken = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        backgroundColor = palette.background
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panned(_:))))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func tapped() {
        onActivate?()
        _ = becomeFirstResponder()
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let terminal else { return }
        if pan.state == .began {
            panStartOffset = scrollOffset
            altDragRemainder = 0
        }
        if terminal.emulator.usingAlternateScreen {
            // In vim/less/htop, vertical drag emits up/down arrow keys (matches Android).
            altDragRemainder += pan.translation(in: self).y
            pan.setTranslation(.zero, in: self)
            let lines = Int(altDragRemainder / cellHeight)
            if lines != 0 {
                altDragRemainder -= CGFloat(lines) * cellHeight
                let key: TerminalEmulator.Key = lines > 0 ? .up : .down
                for _ in 0..<abs(lines) { terminal.type(key) }
            }
            return
        }
        let lines = Int(pan.translation(in: self).y / cellHeight)
        scrollOffset = max(0, min(terminal.emulator.scrollback.count, panStartOffset + lines))
        setNeedsDisplay()
    }

    @objc private func wheeled(_ pan: UIPanGestureRecognizer) {
        guard let terminal else { return }
        let y = pan.translation(in: self).y
        if pan.state == .began { wheelLastY = y; return }
        let dy = y - wheelLastY
        wheelLastY = y
        let lines = Int(dy / max(8, cellHeight / 2))
        guard lines != 0 else { return }
        if terminal.emulator.usingAlternateScreen {
            let key: TerminalEmulator.Key = lines > 0 ? .up : .down
            for _ in 0..<abs(lines) { terminal.type(key) }
        } else {
            scrollOffset = max(0, min(terminal.emulator.scrollback.count, scrollOffset + lines))
            setNeedsDisplay()
        }
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        if pinch.state == .began { pinchAccum = 1 }
        pinchAccum *= pinch.scale
        pinch.scale = 1
        if pinchAccum >= 1.12 {
            onPinchFont?(1)
            pinchAccum = 1
        } else if pinchAccum <= 0.88 {
            onPinchFont?(-1)
            pinchAccum = 1
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let columns = max(20, Int((bounds.width - 8) / cellWidth))
        let rows = max(5, Int((bounds.height - 8) / cellHeight))
        terminal?.setSize(columns: columns, rows: rows)
    }

    override func draw(_ rect: CGRect) {
        guard let terminal, let ctx = UIGraphicsGetCurrentContext() else { return }
        let emulator = terminal.emulator
        ctx.setFillColor(palette.background.cgColor)
        ctx.fill(bounds)
        let origin = CGPoint(x: 4, y: 4)
        for y in 0..<emulator.rows {
            let line = emulator.line(y, scrollOffset: scrollOffset)
            let top = origin.y + CGFloat(y) * cellHeight
            var x = 0
            while x < line.count {
                let attrs = line[x].attributes
                var end = x + 1
                while end < line.count && line[end].attributes == attrs { end += 1 }
                var fg = palette.color(attrs.foreground, isForeground: true, bold: attrs.bold)
                var bg = palette.color(attrs.background, isForeground: false, bold: false)
                if attrs.inverse { swap(&fg, &bg) }
                if attrs.dim { fg = fg.withAlphaComponent(0.6) }
                let left = origin.x + CGFloat(x) * cellWidth
                if bg != palette.background || attrs.inverse {
                    ctx.setFillColor(bg.cgColor)
                    ctx.fill(CGRect(x: left, y: top, width: CGFloat(end - x) * cellWidth, height: cellHeight))
                }
                var textAttrs: [NSAttributedString.Key: Any] = [.font: attrs.bold ? boldFont : font, .foregroundColor: fg]
                if attrs.underline { textAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if attrs.strikethrough { textAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                for i in x..<end where !line[i].text.isEmpty && line[i].text != " " {
                    (line[i].text as NSString).draw(at: CGPoint(x: origin.x + CGFloat(i) * cellWidth, y: top), withAttributes: textAttrs)
                }
                x = end
            }
        }
        if emulator.cursorVisible && scrollOffset == 0 && isFirstResponder {
            let r = CGRect(x: origin.x + CGFloat(emulator.cursorX) * cellWidth, y: origin.y + CGFloat(emulator.cursorY) * cellHeight,
                           width: cellWidth, height: cellHeight)
            ctx.setFillColor(palette.cursor.withAlphaComponent(0.6).cgColor)
            ctx.fill(r)
        }
    }

    // MARK: Typing

    override var canBecomeFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        setNeedsDisplay()
        return ok
    }

    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark

    func insertText(_ text: String) {
        scrollOffset = 0
        terminal?.type(text == "\n" ? "\r" : text)
    }

    func deleteBackward() { terminal?.type(.backspace) }

    static func controlCode(for scalar: UnicodeScalar) -> UInt8? {
        switch scalar.value {
        case 0x61...0x7A: return UInt8(scalar.value - 0x60)
        case 0x41...0x5A: return UInt8(scalar.value - 0x40)
        case 0x40, 0x32: return 0
        case 0x5B, 0x33: return 0x1B
        case 0x5C, 0x34: return 0x1C
        case 0x5D, 0x35: return 0x1D
        case 0x5E, 0x36: return 0x1E
        case 0x5F, 0x37, 0x2F: return 0x1F
        case 0x3F, 0x38: return 0x7F
        default: return nil
        }
    }

    /// Hardware keyboard: iTerm2-style chords (⌘ or Ctrl+Alt), arrows, Esc, Ctrl, Option, F-keys.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let terminal else { unhandled.insert(press); continue }
            scrollOffset = 0
            let flags = key.modifierFlags
            let isChord = flags.contains(.command) || (flags.contains(.control) && flags.contains(.alternate))
            if isChord, onShortcut?(key.keyCode, flags.contains(.shift)) == true {
                continue
            }
            if let special = Self.specialKey(key.keyCode, shift: flags.contains(.shift)) {
                terminal.type(special)
            } else if flags.contains(.control), let scalar = key.charactersIgnoringModifiers.unicodeScalars.first,
                      let code = Self.controlCode(for: scalar) {
                terminal.sendRaw(Data([code]))
            } else if flags.contains(.alternate), !key.charactersIgnoringModifiers.isEmpty,
                      !flags.contains(.command) {
                terminal.type("\u{1B}" + key.charactersIgnoringModifiers)
            } else if flags.contains(.command) && key.charactersIgnoringModifiers == "v" {
                if let text = UIPasteboard.general.string { terminal.paste(text) }
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    static func specialKey(_ code: UIKeyboardHIDUsage, shift: Bool) -> TerminalEmulator.Key? {
        switch code {
        case .keyboardUpArrow: return .up
        case .keyboardDownArrow: return .down
        case .keyboardLeftArrow: return .left
        case .keyboardRightArrow: return .right
        case .keyboardHome: return .home
        case .keyboardEnd: return .end
        case .keyboardPageUp: return .pageUp
        case .keyboardPageDown: return .pageDown
        case .keyboardDeleteForward: return .delete
        case .keyboardEscape: return .escape
        case .keyboardTab: return shift ? .backTab : nil
        case .keyboardF1: return .function(1)
        case .keyboardF2: return .function(2)
        case .keyboardF3: return .function(3)
        case .keyboardF4: return .function(4)
        case .keyboardF5: return .function(5)
        case .keyboardF6: return .function(6)
        case .keyboardF7: return .function(7)
        case .keyboardF8: return .function(8)
        case .keyboardF9: return .function(9)
        case .keyboardF10: return .function(10)
        case .keyboardF11: return .function(11)
        case .keyboardF12: return .function(12)
        default: return nil
        }
    }
}

struct TerminalScreen: UIViewRepresentable {
    let terminal: RemoteTerminal
    let theme: [String: String]
    let fontSize: CGFloat
    let isActivePane: Bool
    let keyboardRequestToken: Int
    let onActivate: () -> Void
    let onPinchFont: (CGFloat) -> Void
    let onShortcut: (UIKeyboardHIDUsage, Bool) -> Bool

    func makeUIView(context: Context) -> TerminalUIView {
        let view = TerminalUIView()
        view.terminal = terminal
        view.palette = TerminalPalette(theme: theme)
        view.fontSize = fontSize
        view.onActivate = onActivate
        view.onPinchFont = onPinchFont
        view.onShortcut = onShortcut
        view.lastKeyboardToken = keyboardRequestToken
        if isActivePane {
            DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        }
        return view
    }

    func updateUIView(_ view: TerminalUIView, context: Context) {
        if view.terminal !== terminal { view.terminal = terminal }
        view.palette = TerminalPalette(theme: theme)
        view.fontSize = fontSize
        view.onActivate = onActivate
        view.onPinchFont = onPinchFont
        view.onShortcut = onShortcut
        if keyboardRequestToken != view.lastKeyboardToken {
            view.lastKeyboardToken = keyboardRequestToken
            if isActivePane {
                DispatchQueue.main.async { _ = view.becomeFirstResponder() }
            }
        }
    }
}
