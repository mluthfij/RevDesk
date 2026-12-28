package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;

/**
 * The Mac key row above the virtual keyboard: sticky ⌃ ⌥ ⇧ ⌘ and the INPUT_HARDWARE_KEY presses a
 * key makes with them, the way a Mac keyboard sends them (modifiers down, key down and up,
 * modifiers up). Characters from the soft keyboard map to keys of the Mac's ABC (US) layout.
 *
 * <p>Each modifier cycles OFF → ONCE (for the next key) → LOCKED (until tapped again) → OFF.
 * Pure Java, so the JVM tests run without android.jar.
 */
public final class MacKeyRow {
    public static final int OFF = 0;
    public static final int ONCE = 1;
    public static final int LOCKED = 2;

    /** Modifier indexes, in the order a Mac keyboard presses them. */
    public static final int CONTROL = 0;
    public static final int OPTION = 1;
    public static final int SHIFT = 2;
    public static final int COMMAND = 3;
    private static final int[] MOD_BITS = {
            HardwareKeys.MOD_CONTROL, HardwareKeys.MOD_OPTION, HardwareKeys.MOD_SHIFT, HardwareKeys.MOD_COMMAND};
    private static final int[] MOD_KEYS = {59, 58, 56, 55};

    // macOS virtual key codes (kVK_*).
    public static final int KEY_A = 0;
    public static final int KEY_Z = 6;
    public static final int KEY_C = 8;
    public static final int KEY_V = 9;
    public static final int KEY_RETURN = 36;
    public static final int KEY_TAB = 48;
    public static final int KEY_DELETE = 51;
    public static final int KEY_ESCAPE = 53;
    public static final int KEY_LEFT = 123;
    public static final int KEY_RIGHT = 124;
    public static final int KEY_DOWN = 125;
    public static final int KEY_UP = 126;

    /** Set on keyForChar's result when the character needs Shift. */
    public static final int NEEDS_SHIFT = 0x100;

    /** One INPUT_HARDWARE_KEY message. */
    public static final class Press {
        public final boolean down;
        public final int macKeyCode;
        public final int modifiers;

        Press(boolean down, int macKeyCode, int modifiers) {
            this.down = down;
            this.macKeyCode = macKeyCode;
            this.modifiers = modifiers;
        }

        @Override
        public String toString() {
            return (down ? "down " : "up ") + macKeyCode + "/" + modifiers;
        }
    }

    private final int[] state = new int[MOD_BITS.length];

    /** Taps a modifier button; returns its new state. */
    public int tapModifier(int index) {
        state[index] = (state[index] + 1) % 3;
        return state[index];
    }

    public int state(int index) {
        return state[index];
    }

    /** Whether any modifier waits for a key. */
    public boolean anyArmed() {
        return armedBits() != 0;
    }

    /** The HardwareKeys.MOD_* bits of the modifiers that are on. */
    public int armedBits() {
        int bits = 0;
        for (int i = 0; i < state.length; i++) if (state[i] != OFF) bits |= MOD_BITS[i];
        return bits;
    }

    /** Turns every modifier off, locked ones too (the bar closed or the session ended). */
    public void clear() {
        java.util.Arrays.fill(state, OFF);
    }

    /**
     * Tapping a key with the modifiers that are on plus {@code extraBits} (Shift for a capital,
     * ⌘ for a shortcut button). Modifiers set to ONCE are used up.
     */
    public List<Press> tap(int macKeyCode, int extraBits) {
        int bits = armedBits() | extraBits;
        List<Press> presses = new ArrayList<>();
        int held = 0;
        for (int i = 0; i < MOD_BITS.length; i++) {
            if ((bits & MOD_BITS[i]) == 0) continue;
            held |= MOD_BITS[i];
            presses.add(new Press(true, MOD_KEYS[i], held));
        }
        presses.add(new Press(true, macKeyCode, bits));
        presses.add(new Press(false, macKeyCode, bits));
        for (int i = MOD_BITS.length - 1; i >= 0; i--) {
            if ((bits & MOD_BITS[i]) == 0) continue;
            held &= ~MOD_BITS[i];
            presses.add(new Press(false, MOD_KEYS[i], held));
        }
        for (int i = 0; i < state.length; i++) if (state[i] == ONCE) state[i] = OFF;
        return presses;
    }

    /**
     * The Mac key for a character on the ABC (US) layout, with NEEDS_SHIFT set when it is typed
     * with Shift; -1 when the layout has no key for it.
     */
    public static int keyForChar(char c) {
        if (c >= 'a' && c <= 'z') return LETTERS[c - 'a'];
        if (c >= 'A' && c <= 'Z') return LETTERS[c - 'A'] | NEEDS_SHIFT;
        if (c >= '0' && c <= '9') return DIGITS[c - '0'];
        int i = PLAIN.indexOf(c);
        if (i >= 0) return PLAIN_KEYS[i];
        i = SHIFTED.indexOf(c);
        if (i >= 0) return SHIFTED_KEYS[i] | NEEDS_SHIFT;
        return -1;
    }

    private static final int[] LETTERS = {
            0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6};
    private static final int[] DIGITS = {29, 18, 19, 20, 21, 23, 22, 26, 28, 25};
    private static final String PLAIN = " \n\t-=[]\\;',./`";
    private static final int[] PLAIN_KEYS = {49, 36, 48, 27, 24, 33, 30, 42, 41, 39, 43, 47, 44, 50};
    private static final String SHIFTED = ")!@#$%^&*(_+{}|:\"<>?~";
    private static final int[] SHIFTED_KEYS = {29, 18, 19, 20, 21, 23, 22, 26, 28, 25, 27, 24, 33, 30, 42, 41, 39, 43, 47, 44, 50};
}
