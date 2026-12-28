package com.revdesk.client;

/**
 * Parses the text lines revdesk-inputd sends (see android-app/inputd/inputd.c). Pure Java, so the
 * JVM tests cover it; InputDaemonClient does the socket side.
 */
public final class InputdLines {
    public static final int NONE = 0;
    /** M dx dy buttons wheelV wheelH → ints[0..4]. */
    public static final int MOUSE = 1;
    /** K linuxCode value → ints[0..1]. */
    public static final int KEY = 2;
    /** DEVS n → ints[0]. */
    public static final int DEVICE_COUNT = 3;
    /** DEV kind grabbed name → ints[0] = kind bits (1 mouse, 2 keyboard), ints[1] = grabbed, text = name. */
    public static final int DEVICE = 4;

    public static final int KIND_MOUSE = 1;
    public static final int KIND_KEYBOARD = 2;

    /** Result of one parse; reused to keep the per-report path allocation-free. */
    public static final class Parsed {
        public int type;
        public final int[] ints = new int[5];
        public String text;
    }

    private InputdLines() {}

    /** Fills {@code out} and returns its type; NONE for anything malformed or unknown. */
    public static int parse(String line, Parsed out) {
        out.type = NONE;
        out.text = null;
        if (line == null || line.length() < 3) return NONE;
        try {
            if (line.startsWith("M ")) {
                if (!ints(line, 2, 5, out.ints)) return NONE;
                return out.type = MOUSE;
            }
            if (line.startsWith("K ")) {
                if (!ints(line, 2, 2, out.ints)) return NONE;
                return out.type = KEY;
            }
            if (line.startsWith("DEVS ")) {
                out.ints[0] = Integer.parseInt(line.substring(5).trim());
                return out.type = DEVICE_COUNT;
            }
            if (line.startsWith("DEV ")) {
                String[] parts = line.split(" ", 4);
                if (parts.length < 4) return NONE;
                out.ints[0] = "both".equals(parts[1]) ? KIND_MOUSE | KIND_KEYBOARD
                        : "mouse".equals(parts[1]) ? KIND_MOUSE : "keyboard".equals(parts[1]) ? KIND_KEYBOARD : 0;
                if (out.ints[0] == 0) return NONE;
                out.ints[1] = Integer.parseInt(parts[2]);
                out.text = parts[3];
                return out.type = DEVICE;
            }
        } catch (NumberFormatException e) {
            return out.type = NONE;
        }
        return NONE;
    }

    private static boolean ints(String line, int from, int count, int[] into) {
        int n = 0;
        int i = from;
        int len = line.length();
        while (n < count) {
            while (i < len && line.charAt(i) == ' ') i++;
            if (i >= len) return false;
            int start = i;
            if (line.charAt(i) == '-') i++;
            while (i < len && Character.isDigit(line.charAt(i))) i++;
            if (i == start || (i == start + 1 && line.charAt(start) == '-')) return false;
            into[n++] = Integer.parseInt(line.substring(start, i));
        }
        return true;
    }
}
