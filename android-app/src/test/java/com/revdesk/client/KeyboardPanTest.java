package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;

/** Pure JVM tests for KeyboardPan: sliding the Mac's picture out from behind the soft keyboard. */
public final class KeyboardPanTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    // SM-T285 landscape: 1280×800, compose bar plus keyboard covering the bottom 420 px.
    private static final float SCREEN_H = 800f;
    private static final float KEYBOARD_TOP = 380f;

    public static void main(String[] args) {
        run("covered height: nothing while closed, picture or screen bottom minus keyboard top", KeyboardPanTest::maxOffset);
        run("two-finger scroll slides the picture first, hands the rest to the Mac", KeyboardPanTest::nestedScroll);
        run("a touched point is brought above the keyboard, never slid back down", KeyboardPanTest::follow);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " keyboard pan tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void maxOffset() {
        assertNear(KeyboardPan.maxOffset(SCREEN_H, SCREEN_H, -1f), 0f, "closed keyboard covers nothing");
        assertNear(KeyboardPan.maxOffset(SCREEN_H, SCREEN_H, KEYBOARD_TOP), 420f, "full-screen picture");
        // Letterboxed picture ending at 700: only 320 px of it are covered.
        assertNear(KeyboardPan.maxOffset(700f, SCREEN_H, KEYBOARD_TOP), 320f, "letterboxed picture");
        // Zoomed picture running past the screen: what is off screen stays the zoom pan's business.
        assertNear(KeyboardPan.maxOffset(1400f, SCREEN_H, KEYBOARD_TOP), 420f, "zoomed picture");
        assertNear(KeyboardPan.maxOffset(300f, SCREEN_H, KEYBOARD_TOP), 0f, "picture above the keyboard");
    }

    static void nestedScroll() {
        float max = 420f;
        // Fingers move up 100 px: all of it slides the picture, nothing reaches the Mac.
        float[] r = KeyboardPan.scroll(0f, max, -100f);
        assertNear(r[0], -100f, "slid up 100");
        assertNear(r[1], 0f, "nothing left for the Mac");
        // Up 400 more: 320 slide the picture to its limit, 80 scroll the Mac.
        r = KeyboardPan.scroll(r[0], max, -400f);
        assertNear(r[0], -420f, "at the limit");
        assertNear(r[1], -80f, "rest scrolls the Mac");
        // Down 500: the picture comes back to rest, the last 80 scroll the Mac the other way.
        r = KeyboardPan.scroll(r[0], max, 500f);
        assertNear(r[0], 0f, "back at rest");
        assertNear(r[1], 80f, "rest scrolls the Mac back");
        // Nothing covered: every pixel goes to the Mac, as before this feature.
        r = KeyboardPan.scroll(0f, 0f, -60f);
        assertNear(r[0], 0f, "no slide without a keyboard");
        assertNear(r[1], -60f, "Mac gets it all");
        assertNear(KeyboardPan.clamp(-500f, 420f), -420f, "clamp low");
        assertNear(KeyboardPan.clamp(30f, 420f), 0f, "never slides down past rest");
    }

    static void follow() {
        float max = 420f;
        float margin = 48f;
        // A text field tapped at y=600 ends up 600 - (380 - 48) = 268 px up.
        assertNear(KeyboardPan.follow(0f, max, 600f, KEYBOARD_TOP, margin), -268f, "field brought into view");
        // Tapped near the very bottom: as far as the cover allows.
        assertNear(KeyboardPan.follow(0f, max, 790f, KEYBOARD_TOP, margin), -420f, "limited by the cover");
        // Already visible above the keyboard: nothing moves.
        assertNear(KeyboardPan.follow(0f, max, 200f, KEYBOARD_TOP, margin), 0f, "visible point stays");
        assertNear(KeyboardPan.follow(-100f, max, 200f, KEYBOARD_TOP, margin), -100f, "keeps the user's slide");
        // Keyboard closed: no following.
        assertNear(KeyboardPan.follow(-50f, max, 600f, -1f, margin), -50f, "closed keyboard");
    }

    private static void run(String name, Runnable test) {
        try {
            test.run();
            passed++;
            System.out.println("PASS " + name);
        } catch (AssertionError e) {
            failures.add(name + ": " + e.getMessage());
            System.out.println("FAIL " + name + ": " + e.getMessage());
        }
    }

    private static void assertNear(float actual, float expected, String what) {
        if (Math.abs(actual - expected) > 0.01f) {
            throw new AssertionError(what + ": expected " + expected + ", got " + actual);
        }
    }
}
