package com.revdesk.client;

/**
 * Translates a physical keyboard key on the tablet (Bluetooth or USB keyboard) to the macOS
 * virtual key code (kVK_*) and modifier bits of INPUT_HARDWARE_KEY.
 *
 * <p>Pure Java so the JVM tests run without android.jar: the Android KeyEvent constants are
 * spelled out as numbers (their values are fixed API).
 */
public final class HardwareKeys {
    /** Modifier bits on the wire (HardwareKeyModifiers on the host). */
    public static final int MOD_SHIFT = 1;
    public static final int MOD_CONTROL = 1 << 1;
    public static final int MOD_OPTION = 1 << 2;
    public static final int MOD_COMMAND = 1 << 3;
    public static final int MOD_CAPS_LOCK = 1 << 4;
    public static final int MOD_FUNCTION = 1 << 5;

    // android.view.KeyEvent meta state bits.
    static final int META_SHIFT_ON = 0x1;
    static final int META_ALT_ON = 0x2;
    static final int META_FUNCTION_ON = 0x8;
    static final int META_CTRL_ON = 0x1000;
    static final int META_META_ON = 0x10000;
    static final int META_CAPS_LOCK_ON = 0x100000;

    // android.view.KeyEvent key codes that swap places with "Ctrl ↔ ⌘".
    static final int KEYCODE_CTRL_LEFT = 113;
    static final int KEYCODE_CTRL_RIGHT = 114;
    static final int KEYCODE_META_LEFT = 117;
    static final int KEYCODE_META_RIGHT = 118;

    private static final int[] MAC_BY_ANDROID = new int[256];

    static {
        java.util.Arrays.fill(MAC_BY_ANDROID, -1);
        // Letters: KEYCODE_A (29) .. KEYCODE_Z (54).
        int[] letters = {0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6};
        for (int i = 0; i < letters.length; i++) MAC_BY_ANDROID[29 + i] = letters[i];
        // Digits: KEYCODE_0 (7) .. KEYCODE_9 (16).
        int[] digits = {29, 18, 19, 20, 21, 23, 22, 26, 28, 25};
        for (int i = 0; i < digits.length; i++) MAC_BY_ANDROID[7 + i] = digits[i];
        map(55, 43);   // COMMA
        map(56, 47);   // PERIOD
        map(57, 58);   // ALT_LEFT → Option
        map(58, 61);   // ALT_RIGHT → right Option
        map(59, 56);   // SHIFT_LEFT
        map(60, 60);   // SHIFT_RIGHT
        map(61, 48);   // TAB
        map(62, 49);   // SPACE
        map(66, 36);   // ENTER → Return
        map(67, 51);   // DEL (backspace) → Delete
        map(68, 50);   // GRAVE
        map(69, 27);   // MINUS
        map(70, 24);   // EQUALS
        map(71, 33);   // LEFT_BRACKET
        map(72, 30);   // RIGHT_BRACKET
        map(73, 42);   // BACKSLASH
        map(74, 41);   // SEMICOLON
        map(75, 39);   // APOSTROPHE
        map(76, 44);   // SLASH
        map(19, 126);  // DPAD_UP
        map(20, 125);  // DPAD_DOWN
        map(21, 123);  // DPAD_LEFT
        map(22, 124);  // DPAD_RIGHT
        map(92, 116);  // PAGE_UP
        map(93, 121);  // PAGE_DOWN
        map(111, 53);  // ESCAPE
        map(112, 117); // FORWARD_DEL
        map(KEYCODE_CTRL_LEFT, 59);
        map(KEYCODE_CTRL_RIGHT, 62);
        map(115, 57);  // CAPS_LOCK
        map(KEYCODE_META_LEFT, 55);  // Windows / ⌘ key → Command
        map(KEYCODE_META_RIGHT, 54);
        map(119, 63);  // FUNCTION
        map(122, 115); // MOVE_HOME
        map(123, 119); // MOVE_END
        map(124, 114); // INSERT → Help (where a Mac keyboard has it)
        int[] fKeys = {122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111};  // F1 .. F12
        for (int i = 0; i < fKeys.length; i++) MAC_BY_ANDROID[131 + i] = fKeys[i];
        map(143, 71);  // NUM_LOCK → keypad Clear
        int[] keypad = {82, 83, 84, 85, 86, 87, 88, 89, 91, 92};  // NUMPAD_0 .. NUMPAD_9
        for (int i = 0; i < keypad.length; i++) MAC_BY_ANDROID[144 + i] = keypad[i];
        map(154, 75);  // NUMPAD_DIVIDE
        map(155, 67);  // NUMPAD_MULTIPLY
        map(156, 78);  // NUMPAD_SUBTRACT
        map(157, 69);  // NUMPAD_ADD
        map(158, 65);  // NUMPAD_DOT
        map(159, 43);  // NUMPAD_COMMA (no keypad comma on ANSI Macs)
        map(160, 76);  // NUMPAD_ENTER
        map(161, 81);  // NUMPAD_EQUALS
    }

    private HardwareKeys() {}

    private static void map(int android, int mac) {
        MAC_BY_ANDROID[android] = mac;
    }

    /**
     * The macOS key code for an Android key code, or -1 when the Mac has no such key (volume,
     * media and system keys stay with the tablet). {@code swapControlCommand} trades Ctrl and the
     * ⌘/Windows key, for PC keyboards and because Android keeps some ⌘ shortcuts for itself.
     */
    public static int macKeyCode(int androidKeyCode, boolean swapControlCommand) {
        if (swapControlCommand) androidKeyCode = swapped(androidKeyCode);
        if (androidKeyCode < 0 || androidKeyCode >= MAC_BY_ANDROID.length) return -1;
        return MAC_BY_ANDROID[androidKeyCode];
    }

    /** MOD_* bits for an Android meta state. */
    public static int modifiers(int metaState, boolean swapControlCommand) {
        boolean ctrl = (metaState & META_CTRL_ON) != 0;
        boolean meta = (metaState & META_META_ON) != 0;
        if (swapControlCommand) {
            boolean t = ctrl;
            ctrl = meta;
            meta = t;
        }
        int mods = 0;
        if ((metaState & META_SHIFT_ON) != 0) mods |= MOD_SHIFT;
        if (ctrl) mods |= MOD_CONTROL;
        if ((metaState & META_ALT_ON) != 0) mods |= MOD_OPTION;
        if (meta) mods |= MOD_COMMAND;
        if ((metaState & META_CAPS_LOCK_ON) != 0) mods |= MOD_CAPS_LOCK;
        if ((metaState & META_FUNCTION_ON) != 0) mods |= MOD_FUNCTION;
        return mods;
    }

    private static int swapped(int keyCode) {
        switch (keyCode) {
            case KEYCODE_CTRL_LEFT: return KEYCODE_META_LEFT;
            case KEYCODE_CTRL_RIGHT: return KEYCODE_META_RIGHT;
            case KEYCODE_META_LEFT: return KEYCODE_CTRL_LEFT;
            case KEYCODE_META_RIGHT: return KEYCODE_CTRL_RIGHT;
            default: return keyCode;
        }
    }
}
