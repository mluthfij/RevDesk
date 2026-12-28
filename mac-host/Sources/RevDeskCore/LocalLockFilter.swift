import Foundation

/// Decides, event by event, what the local input lock does with the Mac's own keyboard, trackpad
/// and mouse while the tablet drives the Mac. Pure logic (raw CGEvent numbers, no CoreGraphics), so
/// every rule is unit-tested without an event tap or Accessibility permission.
///
/// Rules, in order:
/// 1. Events carrying RevDesk's marker come from the tablet: always pass, never unlock. Ctrl+C sent
///    from the tablet is an ordinary copy.
/// 2. Ctrl+C on the Mac's keyboard (physical C key, Control held, no Command / Option) unlocks.
/// 3. Five clicks on the Mac's trackpad or mouse within two seconds unlock (macOS Secure Input
///    hides keystrokes from event taps, but not clicks).
/// 4. A key or button that was already held when the lock engaged may still be released, so no
///    app is left believing it is held down.
/// 5. Media keys (volume, brightness) are dropped; other system-defined events pass.
/// 6. Everything else from the Mac's own hardware is dropped.
public struct LocalLockFilter {
    public enum Decision: Equatable {
        case pass
        case drop
        case unlock(InputLockReason)
    }

    /// What a dropped event was, for the summary logged when the lock is released (never contents).
    public enum Category: Equatable {
        case key
        case pointer
        case scroll
        case gesture
        case system
        case other
    }

    /// Raw CGEventType values (CGEventTypes.h / NSEvent.EventType).
    public enum EventType {
        public static let null: UInt32 = 0
        public static let leftMouseDown: UInt32 = 1
        public static let leftMouseUp: UInt32 = 2
        public static let rightMouseDown: UInt32 = 3
        public static let rightMouseUp: UInt32 = 4
        public static let mouseMoved: UInt32 = 5
        public static let leftMouseDragged: UInt32 = 6
        public static let rightMouseDragged: UInt32 = 7
        public static let keyDown: UInt32 = 10
        public static let keyUp: UInt32 = 11
        public static let flagsChanged: UInt32 = 12
        public static let systemDefined: UInt32 = 14
        public static let rotate: UInt32 = 18
        public static let beginGesture: UInt32 = 19
        public static let endGesture: UInt32 = 20
        public static let scrollWheel: UInt32 = 22
        public static let tabletPointer: UInt32 = 23
        public static let tabletProximity: UInt32 = 24
        public static let otherMouseDown: UInt32 = 25
        public static let otherMouseUp: UInt32 = 26
        public static let otherMouseDragged: UInt32 = 27
        public static let gesture: UInt32 = 29
        public static let magnify: UInt32 = 30
        public static let swipe: UInt32 = 31
        public static let smartMagnify: UInt32 = 32
        public static let quickLook: UInt32 = 33
        public static let pressure: UInt32 = 34
        public static let directTouch: UInt32 = 37
        public static let changeMode: UInt32 = 38
    }

    /// Raw CGEventFlags bits.
    public enum Flags {
        public static let shift: UInt64 = 0x0002_0000
        public static let control: UInt64 = 0x0004_0000
        public static let option: UInt64 = 0x0008_0000
        public static let command: UInt64 = 0x0010_0000
    }

    /// kVK_ANSI_C: the physical C key, whatever the keyboard layout.
    public static let unlockKeyCode: UInt16 = 8
    /// kVK_Control / kVK_RightControl.
    public static let controlKeyCodes: Set<UInt16> = [59, 62]
    public static let unlockClickCount = 5
    public static let unlockClickWindow: Double = 2.0
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS: volume, brightness, play/pause and other media keys.
    public static let mediaKeySubtype = 8

    /// Keys (virtual key codes) and mouse buttons held when the lock engaged.
    public private(set) var releasableKeys: Set<UInt16>
    public private(set) var releasableButtons: Set<Int>
    private var controlDown = false
    private var clickTimes: [Double] = []

    public init(heldKeys: Set<UInt16> = [], heldButtons: Set<Int> = []) {
        releasableKeys = heldKeys
        releasableButtons = heldButtons
        controlDown = !heldKeys.isDisjoint(with: Self.controlKeyCodes)
    }

    /// - Parameters:
    ///   - fromTablet: the event carries RevDesk's event source marker.
    ///   - keyCode: kCGKeyboardEventKeycode for key and flags-changed events.
    ///   - mouseButton: kCGMouseEventButtonNumber for mouse events (0 left, 1 right, 2+ other).
    ///   - systemSubtype: NSEvent subtype for system-defined events.
    ///   - timestamp: seconds, any monotonic clock.
    public mutating func decide(
        type: UInt32, fromTablet: Bool, keyCode: UInt16 = 0, flags: UInt64 = 0,
        mouseButton: Int = 0, systemSubtype: Int? = nil, timestamp: Double
    ) -> Decision {
        if fromTablet { return .pass }
        switch type {
        case EventType.null:
            return .pass

        case EventType.flagsChanged:
            if Self.controlKeyCodes.contains(keyCode) { controlDown = flags & Flags.control != 0 }
            if releasableKeys.contains(keyCode) {
                releasableKeys.remove(keyCode)
                return .pass
            }
            return .drop

        case EventType.keyDown:
            let control = flags & Flags.control != 0 || controlDown
            let blocked = flags & (Flags.command | Flags.option) != 0
            if keyCode == Self.unlockKeyCode, control, !blocked { return .unlock(.macShortcut) }
            return .drop

        case EventType.keyUp:
            if releasableKeys.remove(keyCode) != nil { return .pass }
            return .drop

        case EventType.leftMouseDown:
            clickTimes.append(timestamp)
            clickTimes.removeAll { timestamp - $0 > Self.unlockClickWindow }
            if clickTimes.count >= Self.unlockClickCount {
                clickTimes.removeAll()
                return .unlock(.macClicks)
            }
            return .drop

        case EventType.leftMouseUp, EventType.rightMouseUp, EventType.otherMouseUp:
            let button = type == EventType.leftMouseUp ? 0 : type == EventType.rightMouseUp ? 1 : mouseButton
            if releasableButtons.remove(button) != nil { return .pass }
            return .drop

        case EventType.systemDefined:
            return systemSubtype == Self.mediaKeySubtype ? .drop : .pass

        default:
            return .drop
        }
    }

    public static func category(of type: UInt32) -> Category {
        switch type {
        case EventType.keyDown, EventType.keyUp, EventType.flagsChanged:
            return .key
        case EventType.leftMouseDown, EventType.leftMouseUp, EventType.rightMouseDown, EventType.rightMouseUp,
             EventType.mouseMoved, EventType.leftMouseDragged, EventType.rightMouseDragged,
             EventType.otherMouseDown, EventType.otherMouseUp, EventType.otherMouseDragged,
             EventType.tabletPointer, EventType.tabletProximity:
            return .pointer
        case EventType.scrollWheel:
            return .scroll
        case EventType.gesture, EventType.magnify, EventType.swipe, EventType.rotate, EventType.beginGesture,
             EventType.endGesture, EventType.smartMagnify, EventType.quickLook, EventType.pressure,
             EventType.directTouch, EventType.changeMode:
            return .gesture
        case EventType.systemDefined:
            return .system
        default:
            return .other
        }
    }
}
