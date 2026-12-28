package com.revdesk.client;

/**
 * How far the Mac's picture slides up while the compose bar and soft keyboard cover the bottom of
 * the tablet, so the covered part can still be seen.
 *
 * <p>The offset is in tablet pixels, never positive: 0 leaves the picture where it is, and the most
 * it can go is minus the covered height (the bottom of the picture then sits on the compose bar).
 * A two-finger scroll moves this offset first and hands the rest to the Mac, the way a page scrolls
 * up out of the keyboard's way before its inner list does. Both follow the fingers.
 *
 * <p>Plain Java with no android.* so the desktop tests can drive it.
 */
final class KeyboardPan {
    private KeyboardPan() {}

    /**
     * Height of the picture hidden behind the keyboard, in pixels: what the offset may undo.
     *
     * @param pictureBottom where the picture's bottom edge sits without this offset (zoom included)
     * @param screenHeight the tablet's screen height; a zoomed picture past it is out of view anyway
     * @param keyboardTop top of the compose bar, or negative when it is closed
     */
    static float maxOffset(float pictureBottom, float screenHeight, float keyboardTop) {
        if (keyboardTop < 0) return 0f;
        float visibleBottom = Math.min(pictureBottom, screenHeight);
        return Math.max(0f, visibleBottom - keyboardTop);
    }

    static float clamp(float offset, float maxOffset) {
        return Math.max(-Math.max(0f, maxOffset), Math.min(0f, offset));
    }

    /**
     * Applies a finger movement of {@code dy} pixels (positive = down) to the offset.
     *
     * @return {new offset, the pixels left over for the Mac}
     */
    static float[] scroll(float offset, float maxOffset, float dy) {
        float next = clamp(offset + dy, maxOffset);
        return new float[] {next, dy - (next - offset)};
    }

    /**
     * The offset that brings a point the user touched above the keyboard, or the current one if it
     * is already in view. Only ever slides up: following never undoes the user's own scroll down
     * past what the point needs.
     *
     * @param pointY where the point sits on screen with the current offset
     * @param margin room to keep between the point and the keyboard
     */
    static float follow(float offset, float maxOffset, float pointY, float keyboardTop, float margin) {
        if (keyboardTop < 0) return offset;
        float limit = keyboardTop - margin;
        if (pointY <= limit) return clamp(offset, maxOffset);
        return clamp(offset - (pointY - limit), maxOffset);
    }
}
