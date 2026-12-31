package com.revdesk.client;

import java.util.Arrays;

/** Host-JVM checks for {@link DisplayPreset} and the raised bitrate upper bound. */
public final class DisplayPresetTest {
    public static void main(String[] args) {
        check(DisplayPreset.indexForKey(null) == 0, "null key -> auto");
        check(DisplayPreset.indexForKey("unknown") == 0, "unknown key -> auto");
        check(DisplayPreset.indexForKey("2200x1440") == 3, "matepad index");
        check("2560x1600".equals(DisplayPreset.keyAt(4)), "qhd key");
        check(DisplayPreset.KEY_AUTO.equals(DisplayPreset.keyAt(99)), "out-of-range key -> auto");

        checkSize(DisplayPreset.resolve("auto", 2_200, 1_440), 2_200, 1_440, "auto matepad");
        checkSize(DisplayPreset.resolve("auto", 1_440, 2_200), 2_200, 1_440, "auto portrait swapped");
        checkSize(DisplayPreset.resolve("auto", 1_281, 801), 1_280, 800, "odd aligned down");
        checkSize(DisplayPreset.resolve("auto", 2_800, 1_840), 2_434, 1_600, "oversized preserves aspect");
        checkSize(DisplayPreset.resolve("auto", 100, 50), 320, 240, "tiny clamped up");
        checkSize(DisplayPreset.resolve("auto", 0, 0), 1_280, 800, "zero fallback");
        checkSize(DisplayPreset.resolve("1920x1200", 1_280, 800), 1_920, 1_200, "fixed preset overrides screen");
        check(Protocol.MAX_BITRATE_KBPS == 12_000, "max bitrate 12000 kbps");

        System.out.println("DisplayPresetTest: ok");
    }

    private static void checkSize(int[] actual, int w, int h, String label) {
        if (actual.length != 2 || actual[0] != w || actual[1] != h) {
            throw new AssertionError(label + ": expected [" + w + ", " + h + "] got " + Arrays.toString(actual));
        }
    }

    private static void check(boolean cond, String label) {
        if (!cond) throw new AssertionError(label);
    }
}
