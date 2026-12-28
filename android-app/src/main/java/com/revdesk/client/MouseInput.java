package com.revdesk.client;

/**
 * Turns a physical mouse on the tablet (Bluetooth or USB) into RevDesk's pointer and scroll
 * messages: the pointer sits where the mouse is over the picture, buttons press and release at
 * that spot, and each wheel notch scrolls a fixed distance.
 *
 * <p>Fed with button-state snapshots rather than Android's press / release actions, which
 * arrive through different callbacks depending on hover and Android version. The host holds one
 * button at a time, so a second button pressed while one is held waits for the first to lift.
 * Pure Java (main thread only) so the JVM tests cover it.
 */
public final class MouseInput {
    /** android.view.MotionEvent button-state bits. */
    public static final int BUTTON_PRIMARY = 1;
    public static final int BUTTON_SECONDARY = 1 << 1;

    /** One wheel notch scrolls 1/20 of the picture's height (~40 pt on the 800-pt-high display). */
    public static final int WHEEL_STEP = Protocol.INPUT_FULL_SCALE / 20;

    public interface Sink {
        void pointer(int action, int button, int x, int y);

        void scroll(int phase, int dx, int dy, int x, int y);
    }

    private final Sink sink;
    private int held = -1;
    private int lastX = -1;
    private int lastY = -1;

    public MouseInput(Sink sink) {
        this.sink = sink;
    }

    /** Position (0..65535 across the picture) and Android button state of one mouse sample. */
    public void onSample(int x, int y, int buttonState) {
        if (x != lastX || y != lastY) {
            lastX = x;
            lastY = y;
            sink.pointer(Protocol.POINTER_MOVE, held < 0 ? Protocol.BUTTON_LEFT : held, x, y);
        }
        boolean left = (buttonState & BUTTON_PRIMARY) != 0;
        boolean right = (buttonState & BUTTON_SECONDARY) != 0;
        if (held == Protocol.BUTTON_LEFT && !left) release();
        if (held == Protocol.BUTTON_RIGHT && !right) release();
        if (held < 0) {
            if (left) press(Protocol.BUTTON_LEFT);
            else if (right) press(Protocol.BUTTON_RIGHT);
        }
    }

    /**
     * A wheel notch at (x, y): Android's AXIS_VSCROLL is positive away from the user, AXIS_HSCROLL
     * positive to the right. Wheel away shows what is above, like a Mac with natural scrolling off.
     */
    public void onWheel(int x, int y, float vscroll, float hscroll) {
        int dy = Math.round(vscroll * WHEEL_STEP);
        int dx = Math.round(-hscroll * WHEEL_STEP);
        if (dx == 0 && dy == 0) return;
        dx = clamp16(dx);
        dy = clamp16(dy);
        sink.scroll(Protocol.SCROLL_BEGAN, dx, dy, x, y);
        sink.scroll(Protocol.SCROLL_ENDED, 0, 0, x, y);
    }

    /** Lifts a held button (the stream is ending or the tablet lost focus). */
    public void cancel() {
        if (held >= 0) release();
        lastX = -1;
        lastY = -1;
    }

    public boolean isPressed() {
        return held >= 0;
    }

    private void press(int button) {
        held = button;
        sink.pointer(Protocol.POINTER_DOWN, button, Math.max(lastX, 0), Math.max(lastY, 0));
    }

    private void release() {
        int button = held;
        held = -1;
        sink.pointer(Protocol.POINTER_UP, button, Math.max(lastX, 0), Math.max(lastY, 0));
    }

    private static int clamp16(int v) {
        return Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, v));
    }
}
