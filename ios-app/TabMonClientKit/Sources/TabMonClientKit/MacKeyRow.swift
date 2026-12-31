import Foundation
import RevDeskCore

/// Sticky modifier row above the on-screen keyboard (`⌃ ⌥ ⇧ ⌘` or `Ctrl Alt Shift Win`)
/// and hardware key press sequence builder matching Android's `MacKeyRow`.
public final class MacKeyRow {
    public enum ModifierState: Int, Sendable {
        case off = 0
        case once = 1
        case locked = 2
    }

    public enum Modifier: Int, CaseIterable, Sendable {
        case control = 0
        case option = 1
        case shift = 2
        case command = 3

        var bit: HardwareKeyModifiers {
            switch self {
            case .control: return .control
            case .option: return .option
            case .shift: return .shift
            case .command: return .command
            }
        }

        var keyCode: UInt16 {
            switch self {
            case .control: return 59
            case .option: return 58
            case .shift: return 56
            case .command: return 55
            }
        }
    }

    public struct Press: Equatable, Sendable {
        public let down: Bool
        public let keyCode: UInt16
        public let modifiers: HardwareKeyModifiers

        public init(down: Bool, keyCode: UInt16, modifiers: HardwareKeyModifiers) {
            self.down = down
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
    }

    public static let keyA: UInt16 = 0
    public static let keyZ: UInt16 = 6
    public static let keyC: UInt16 = 8
    public static let keyV: UInt16 = 9
    public static let keyReturn: UInt16 = 36
    public static let keyTab: UInt16 = 48
    public static let keyDelete: UInt16 = 51
    public static let keyEscape: UInt16 = 53
    public static let keyLeft: UInt16 = 123
    public static let keyRight: UInt16 = 124
    public static let keyDown: UInt16 = 125
    public static let keyUp: UInt16 = 126

    private var states: [ModifierState] = [.off, .off, .off, .off]

    public init() {}

    @discardableResult
    public func tap(_ modifier: Modifier) -> ModifierState {
        let next = ModifierState(rawValue: (states[modifier.rawValue].rawValue + 1) % 3) ?? .off
        states[modifier.rawValue] = next
        return next
    }

    public func state(_ modifier: Modifier) -> ModifierState {
        states[modifier.rawValue]
    }

    public var armedModifiers: HardwareKeyModifiers {
        var bits: HardwareKeyModifiers = []
        for mod in Modifier.allCases where states[mod.rawValue] != .off {
            bits.insert(mod.bit)
        }
        return bits
    }

    public var anyArmed: Bool { !armedModifiers.isEmpty }

    public func clear() {
        states = [.off, .off, .off, .off]
    }

    public func tap(keyCode: UInt16, extra: HardwareKeyModifiers = []) -> [Press] {
        let bits = armedModifiers.union(extra)
        var presses: [Press] = []
        var held: HardwareKeyModifiers = []
        for mod in Modifier.allCases where bits.contains(mod.bit) {
            held.insert(mod.bit)
            presses.append(Press(down: true, keyCode: mod.keyCode, modifiers: held))
        }
        presses.append(Press(down: true, keyCode: keyCode, modifiers: bits))
        presses.append(Press(down: false, keyCode: keyCode, modifiers: bits))
        for mod in Modifier.allCases.reversed() where bits.contains(mod.bit) {
            held.remove(mod.bit)
            presses.append(Press(down: false, keyCode: mod.keyCode, modifiers: held))
        }
        for i in states.indices where states[i] == .once {
            states[i] = .off
        }
        return presses
    }

    /// Maps an ABC (US) character to a macOS virtual key code + whether Shift is needed.
    public static func key(for character: Character) -> (code: UInt16, needsShift: Bool)? {
        guard let ascii = character.asciiValue else { return nil }
        if ascii >= 0x61 && ascii <= 0x7A {
            return (letters[Int(ascii - 0x61)], false)
        }
        if ascii >= 0x41 && ascii <= 0x5A {
            return (letters[Int(ascii - 0x41)], true)
        }
        if ascii >= 0x30 && ascii <= 0x39 {
            return (digits[Int(ascii - 0x30)], false)
        }
        if let code = plainMap[character] { return (code, false) }
        if let code = shiftedMap[character] { return (code, true) }
        return nil
    }

    private static let letters: [UInt16] = [
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
        45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
    ]
    private static let digits: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
    private static let plainMap: [Character: UInt16] = [
        " ": 49, "\r": 36, "\n": 36, "\t": 48,
        "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42,
        ";": 41, "'": 39, "`": 50, ",": 43, ".": 47, "/": 44,
    ]
    private static let shiftedMap: [Character: UInt16] = [
        "_": 27, "+": 24, "{": 33, "}": 30, "|": 42,
        ":": 41, "\"": 39, "~": 50, "<": 43, ">": 47, "?": 44,
        "!": 18, "@": 19, "#": 20, "$": 21, "%": 23,
        "^": 22, "&": 26, "*": 28, "(": 25, ")": 29,
    ]
}
