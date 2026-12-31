package com.revdesk.client;

/**
 * Selectable virtual display resolution presets sent in HELLO.
 * Kept platform-independent so android-app/test.sh exercises it on the host JVM.
 */
public final class DisplayPreset {
    public static final String KEY_AUTO = "auto";
    public static final String[] KEYS = {
            KEY_AUTO, "1280x800", "1920x1200", "2200x1440", "2560x1600"
    };
    private static final int[][] SIZES = {
            null,
            {1_280, 800},
            {1_920, 1_200},
            {2_200, 1_440},
            {2_560, 1_600},
    };

    private DisplayPreset() {}

    public static int indexForKey(String key) {
        if (key != null) {
            for (int i = 0; i < KEYS.length; i++) {
                if (KEYS[i].equals(key)) return i;
            }
        }
        return 0;
    }

    public static String keyAt(int index) {
        return index >= 0 && index < KEYS.length ? KEYS[index] : KEY_AUTO;
    }

    /**
     * Resolves a preset key or falls back to the tablet's real screen dimensions, normalized to
     * landscape, scaled proportionally into protocol bounds, and aligned down to even H.264 sizes.
     */
    public static int[] resolve(String key, int screenWidth, int screenHeight) {
        int index = indexForKey(key);
        int[] fixed = SIZES[index];
        if (fixed != null) return new int[]{fixed[0], fixed[1]};
        return normalizeClientSize(screenWidth, screenHeight);
    }

    public static int[] normalizeClientSize(int width, int height) {
        if (width <= 0 || height <= 0) {
            return new int[]{Protocol.DEFAULT_WIDTH, Protocol.DEFAULT_HEIGHT};
        }
        int w = Math.max(width, height);
        int h = Math.min(width, height);
        if (w > Protocol.MAX_WIDTH || h > Protocol.MAX_HEIGHT) {
            double scale = Math.min((double) Protocol.MAX_WIDTH / w, (double) Protocol.MAX_HEIGHT / h);
            w = (int) Math.floor(w * scale);
            h = (int) Math.floor(h * scale);
        }
        w = Math.max(Protocol.MIN_WIDTH, Math.min(Protocol.MAX_WIDTH, w & ~1));
        h = Math.max(Protocol.MIN_HEIGHT, Math.min(Protocol.MAX_HEIGHT, h & ~1));
        return new int[]{w, h};
    }
}
