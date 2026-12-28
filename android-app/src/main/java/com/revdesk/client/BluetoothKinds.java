package com.revdesk.client;

import java.util.Locale;

/**
 * What a Bluetooth device is, from its class of device (or its name when a Bluetooth LE device
 * reports no class). Pure Java so the JVM tests run without android.jar.
 */
public final class BluetoothKinds {
    public static final int KIND_KEYBOARD = 1;
    public static final int KIND_MOUSE = 2;
    public static final int KIND_KEYBOARD_MOUSE = 3;
    /** Gamepad, remote, pen tablet…: a HID device that is not a keyboard or mouse. */
    public static final int KIND_OTHER_INPUT = 4;
    /** No usable class (most Bluetooth LE devices): could be a mouse or keyboard. */
    public static final int KIND_UNKNOWN = 5;
    /** Phone, computer, headphones…: never an input device for the Mac. */
    public static final int KIND_NOT_INPUT = 6;

    /** android.bluetooth.BluetoothClass major class mask and values. */
    static final int MAJOR_MASK = 0x1F00;
    static final int MAJOR_PERIPHERAL = 0x0500;
    static final int MAJOR_UNCATEGORIZED = 0x1F00;
    static final int MAJOR_MISC = 0x0000;
    static final int MINOR_KEYBOARD = 0x40;
    static final int MINOR_POINTING = 0x80;

    private BluetoothKinds() {}

    /** deviceClass: BluetoothClass.getDeviceClass(), or -1 when unknown. */
    public static int kind(int deviceClass, String name) {
        if (deviceClass >= 0) {
            int major = deviceClass & MAJOR_MASK;
            if (major == MAJOR_PERIPHERAL) {
                boolean keyboard = (deviceClass & MINOR_KEYBOARD) != 0;
                boolean pointing = (deviceClass & MINOR_POINTING) != 0;
                if (keyboard && pointing) return KIND_KEYBOARD_MOUSE;
                if (keyboard) return KIND_KEYBOARD;
                if (pointing) return KIND_MOUSE;
                return fromName(name, KIND_OTHER_INPUT);
            }
            if (major != MAJOR_UNCATEGORIZED && major != MAJOR_MISC) return KIND_NOT_INPUT;
        }
        return fromName(name, KIND_UNKNOWN);
    }

    private static int fromName(String name, int fallback) {
        if (name == null) return fallback;
        String n = name.toLowerCase(Locale.ROOT);
        boolean keyboard = n.contains("keyboard") || n.contains("keys") || n.contains("kbd");
        boolean mouse = n.contains("mouse") || n.contains("mice") || n.contains("trackpad") || n.contains("trackball");
        if (keyboard && mouse) return KIND_KEYBOARD_MOUSE;
        if (keyboard) return KIND_KEYBOARD;
        if (mouse) return KIND_MOUSE;
        return fallback;
    }

    public static boolean isKeyboardOrMouse(int kind) {
        return kind == KIND_KEYBOARD || kind == KIND_MOUSE || kind == KIND_KEYBOARD_MOUSE;
    }

    /** Shown in the default list: anything that may be a keyboard or mouse. */
    public static boolean worthListing(int kind, boolean hasName) {
        if (isKeyboardOrMouse(kind) || kind == KIND_OTHER_INPUT) return true;
        return kind == KIND_UNKNOWN && hasName;
    }

    /** Keyboards and mice first, then other input devices, unknown, the rest. */
    public static int sortRank(int kind) {
        switch (kind) {
            case KIND_KEYBOARD_MOUSE:
            case KIND_KEYBOARD:
            case KIND_MOUSE:
                return 0;
            case KIND_OTHER_INPUT: return 1;
            case KIND_UNKNOWN: return 2;
            default: return 3;
        }
    }

    public static String label(int kind) {
        switch (kind) {
            case KIND_KEYBOARD: return "Keyboard";
            case KIND_MOUSE: return "Mouse";
            case KIND_KEYBOARD_MOUSE: return "Keyboard + mouse";
            case KIND_OTHER_INPUT: return "Perangkat input lain";
            case KIND_UNKNOWN: return "Jenis tidak diketahui";
            default: return "Bukan keyboard/mouse";
        }
    }

    public static String icon(int kind) {
        switch (kind) {
            case KIND_KEYBOARD: return "⌨";
            case KIND_MOUSE: return "🖱";
            case KIND_KEYBOARD_MOUSE: return "⌨🖱";
            case KIND_OTHER_INPUT: return "🎮";
            default: return "•";
        }
    }
}
