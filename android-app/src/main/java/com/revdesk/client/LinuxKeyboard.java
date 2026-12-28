package com.revdesk.client;

import java.util.Arrays;
import java.util.LinkedHashSet;
import java.util.Set;

/**
 * Keys of a keyboard read raw from the tablet's kernel (revdesk-inputd "K code value" lines), as
 * INPUT_HARDWARE_KEY presses: Linux key codes become macOS key codes, and the modifiers come from
 * the keys this class saw held (Android's meta state is not involved: the keyboard is grabbed).
 *
 * <p>Caps Lock is never sent as a key: it toggles a state that rides along as MOD_CAPS_LOCK, so
 * the Mac's own Caps Lock light and state are left alone. Pure Java; one thread at a time.
 */
public final class LinuxKeyboard {
    /** One press or release to send. */
    public static final class Press {
        public final boolean down;
        public final boolean repeat;
        public final int macKeyCode;
        public final int modifiers;

        Press(boolean down, boolean repeat, int macKeyCode, int modifiers) {
            this.down = down;
            this.repeat = repeat;
            this.macKeyCode = macKeyCode;
            this.modifiers = modifiers;
        }

        @Override
        public String toString() {
            return (down ? (repeat ? "repeat " : "down ") : "up ") + macKeyCode + " mods " + modifiers;
        }
    }

    // linux/input-event-codes.h
    static final int KEY_LEFTCTRL = 29;
    static final int KEY_LEFTSHIFT = 42;
    static final int KEY_RIGHTSHIFT = 54;
    static final int KEY_LEFTALT = 56;
    static final int KEY_CAPSLOCK = 58;
    static final int KEY_RIGHTCTRL = 97;
    static final int KEY_RIGHTALT = 100;
    static final int KEY_LEFTMETA = 125;
    static final int KEY_RIGHTMETA = 126;

    private static final int[] MAC_BY_LINUX = new int[256];

    static {
        Arrays.fill(MAC_BY_LINUX, -1);
        map(1, 53);                                                       // ESC
        int[] digits = {18, 19, 20, 21, 23, 22, 26, 28, 25, 29};          // KEY_1 .. KEY_0 (2 .. 11)
        for (int i = 0; i < digits.length; i++) MAC_BY_LINUX[2 + i] = digits[i];
        map(12, 27); map(13, 24); map(14, 51); map(15, 48);              // - = Backspace Tab
        int[] qRow = {12, 13, 14, 15, 17, 16, 32, 34, 31, 35};             // Q W E R T Y U I O P (16 .. 25)
        for (int i = 0; i < qRow.length; i++) MAC_BY_LINUX[16 + i] = qRow[i];
        map(26, 33); map(27, 30); map(28, 36);                            // [ ] Enter
        map(KEY_LEFTCTRL, 59);
        int[] aRow = {0, 1, 2, 3, 5, 4, 38, 40, 37};                       // A S D F G H J K L (30 .. 38)
        for (int i = 0; i < aRow.length; i++) MAC_BY_LINUX[30 + i] = aRow[i];
        map(39, 41); map(40, 39); map(41, 50);                            // ; ' `
        map(KEY_LEFTSHIFT, 56); map(43, 42);                              // Shift \
        int[] zRow = {6, 7, 8, 9, 11, 45, 46};                             // Z X C V B N M (44 .. 50)
        for (int i = 0; i < zRow.length; i++) MAC_BY_LINUX[44 + i] = zRow[i];
        map(51, 43); map(52, 47); map(53, 44);                            // , . /
        map(KEY_RIGHTSHIFT, 60); map(55, 67);                             // right Shift, keypad *
        map(KEY_LEFTALT, 58); map(57, 49);                                // Alt → Option, Space
        int[] f1to10 = {122, 120, 99, 118, 96, 97, 98, 100, 101, 109};     // F1 .. F10 (59 .. 68)
        for (int i = 0; i < f1to10.length; i++) MAC_BY_LINUX[59 + i] = f1to10[i];
        map(69, 71);                                                      // Num Lock → keypad Clear
        map(71, 89); map(72, 91); map(73, 92); map(74, 78);               // keypad 7 8 9 -
        map(75, 86); map(76, 87); map(77, 88); map(78, 69);               // keypad 4 5 6 +
        map(79, 83); map(80, 84); map(81, 85); map(82, 82); map(83, 65);  // keypad 1 2 3 0 .
        map(86, 10);                                                      // ISO key left of Z → §
        map(87, 103); map(88, 111);                                       // F11 F12
        map(96, 76); map(KEY_RIGHTCTRL, 62); map(98, 75);                 // keypad Enter, right Ctrl, keypad /
        map(KEY_RIGHTALT, 61);
        map(102, 115); map(103, 126); map(104, 116); map(105, 123);       // Home ↑ PgUp ←
        map(106, 124); map(107, 119); map(108, 125); map(109, 121);       // → End ↓ PgDn
        map(110, 114); map(111, 117);                                     // Insert → Help, Delete → Forward delete
        map(117, 81);                                                     // keypad =
        map(KEY_LEFTMETA, 55); map(KEY_RIGHTMETA, 54);                    // Windows / ⌘ → Command
        int[] f13to20 = {105, 107, 113, 106, 64, 79, 80, 90};               // F13 .. F20 (183 .. 190)
        for (int i = 0; i < f13to20.length; i++) MAC_BY_LINUX[183 + i] = f13to20[i];
    }

    private static void map(int linux, int mac) {
        MAC_BY_LINUX[linux] = mac;
    }

    private final Set<Integer> held = new LinkedHashSet<>();
    private boolean capsLock;

    /** macOS key code for a Linux key code, -1 when the Mac has no such key (media, volume…). */
    public static int macKeyCode(int linuxCode, boolean swapControlCommand) {
        if (swapControlCommand) linuxCode = swapped(linuxCode);
        return linuxCode < 0 || linuxCode >= MAC_BY_LINUX.length ? -1 : MAC_BY_LINUX[linuxCode];
    }

    /**
     * One "K code value" line (value 0 up, 1 down, 2 repeat). Returns what to send, or null for a
     * key the Mac has no use for (and for Caps Lock, which only flips the state).
     */
    public Press onKey(int linuxCode, int value, boolean swapControlCommand) {
        if (linuxCode == KEY_CAPSLOCK) {
            if (value == 1) capsLock = !capsLock;
            return null;
        }
        int mac = macKeyCode(linuxCode, swapControlCommand);
        if (mac < 0) return null;
        boolean down = value != 0;
        if (down) held.add(mac);
        else held.remove(mac);
        return new Press(down, value == 2, mac, modifiers());
    }

    /** Releases for every key still held (the grab ended or the stream stopped). */
    public Press[] releaseAll() {
        Press[] out = new Press[held.size()];
        int i = 0;
        for (Integer code : held) out[i++] = new Press(false, false, code, 0);
        held.clear();
        return out;
    }

    public int modifiers() {
        int m = 0;
        if (held.contains(56) || held.contains(60)) m |= HardwareKeys.MOD_SHIFT;
        if (held.contains(59) || held.contains(62)) m |= HardwareKeys.MOD_CONTROL;
        if (held.contains(58) || held.contains(61)) m |= HardwareKeys.MOD_OPTION;
        if (held.contains(55) || held.contains(54)) m |= HardwareKeys.MOD_COMMAND;
        if (capsLock) m |= HardwareKeys.MOD_CAPS_LOCK;
        return m;
    }

    private static int swapped(int code) {
        switch (code) {
            case KEY_LEFTCTRL: return KEY_LEFTMETA;
            case KEY_RIGHTCTRL: return KEY_RIGHTMETA;
            case KEY_LEFTMETA: return KEY_LEFTCTRL;
            case KEY_RIGHTMETA: return KEY_RIGHTCTRL;
            default: return code;
        }
    }
}
