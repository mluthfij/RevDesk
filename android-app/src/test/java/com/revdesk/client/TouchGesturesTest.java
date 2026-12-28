package com.revdesk.client;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** Drives TouchGestures with synthetic MotionEvent data (plain {@code main}, run by test.sh). */
public final class TouchGesturesTest {
    private static final int W = 1000;
    private static final int H = 500;
    private static final float SLOP = 10;
    private static final long LONG_PRESS_MS = 500;

    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("tap clicks where the finger touched", TouchGesturesTest::tap);
        run("double tap sends two clicks for the Mac to count", TouchGesturesTest::doubleTap);
        run("drag presses at the touch-down point and follows the finger", TouchGesturesTest::drag);
        run("movement seen only at lift still drags", TouchGesturesTest::dragSeenAtLift);
        run("long press right-clicks once, then ignores the finger", TouchGesturesTest::longPress);
        run("a late event still honours the long-press deadline", TouchGesturesTest::lateLongPress);
        run("two-finger tap right-clicks between the fingers", TouchGesturesTest::twoFingerTap);
        run("slow two-finger touch is not a tap", TouchGesturesTest::slowTwoFingerTouch);
        run("three-finger tap toggles the HUD", TouchGesturesTest::threeFingerTap);
        run("three-finger swipe up/down/left/right triggers once", TouchGesturesTest::threeFingerSwipes);
        run("three-finger swipe picks the dominant axis", TouchGesturesTest::threeFingerSwipeDominantAxis);
        run("three-finger short move neither taps nor swipes", TouchGesturesTest::threeFingerShortMove);
        run("three-finger pinch neither swipes nor toggles HUD", TouchGesturesTest::threeFingerPinch);
        run("two-finger scroll follows the fingers", TouchGesturesTest::twoFingerScroll);
        run("lifting one finger keeps scrolling without a jump", TouchGesturesTest::liftOneFingerWhileScrolling);
        run("flick glides, slows down and ends", TouchGesturesTest::flickGlides);
        run("fingers that rested before lifting do not glide", TouchGesturesTest::restBeforeLift);
        run("touch stops a glide without clicking", TouchGesturesTest::touchStopsGlide);
        run("pinch neither scrolls nor clicks", TouchGesturesTest::pinch);
        run("second finger during a drag is ignored", TouchGesturesTest::secondFingerDuringDrag);
        run("cancel releases the button and ends the scroll", TouchGesturesTest::cancel);
        run("new touch finishes a gesture whose UP went missing", TouchGesturesTest::missingUp);
        run("scroll deltas add up without rounding drift", TouchGesturesTest::noDrift);
        run("trackpad move steers cursor from anywhere without jumping", TouchGesturesTest::trackpadMoveRelative);
        run("trackpad tap and double tap click at cursor", TouchGesturesTest::trackpadTapAndDoubleTap);
        run("trackpad tap-then-drag holds left button and moves relatively", TouchGesturesTest::trackpadTapAndDrag);
        run("trackpad long press and two-finger tap right-click at cursor", TouchGesturesTest::trackpadRightClicks);
        run("trackpad two-finger scroll begins at cursor", TouchGesturesTest::trackpadScrollAtCursor);
        run("trackpad three-finger tap and swipe work", TouchGesturesTest::trackpadThreeFinger);
        run("switching mode mid-drag releases held button", TouchGesturesTest::switchModeCancelsOpenDrag);
        run("trackpad move deltas add up without rounding drift", TouchGesturesTest::trackpadNoDrift);
        run("staggered second finger upgrades cursor move to scroll", TouchGesturesTest::staggeredTwoFingerScroll);
        run("staggered three fingers upgrade cursor move to swipe", TouchGesturesTest::staggeredThreeFingerSwipeFromMove);
        run("staggered two fingers inside grace never jerk the cursor", TouchGesturesTest::staggeredTwoFingerInsideGrace);
        run("single-sample centroid teleport spike is ignored", TouchGesturesTest::centroidJumpSpikeIgnored);
        run("third finger joining scroll switches cleanly to swipe", TouchGesturesTest::thirdFingerUpgradesScrollToSwipe);
        run("second finger during trackpad drag is ignored", TouchGesturesTest::secondFingerDuringTrackpadDrag);
        run("pinch zoom in and out emit scale and pan when enabled", TouchGesturesTest::pinchZoomInAndOut);
        run("pinch zoom disabled ignores pinch without scrolling", TouchGesturesTest::pinchDisabledIgnored);
        run("two-finger scroll dominates over small span jitter", TouchGesturesTest::scrollBeatsSmallSpanJitter);
        run("pinch ignores too-close fingers and digitizer jump spikes", TouchGesturesTest::pinchFiltersTinySpanAndSpikes);
        run("lifting one finger while zooming suppresses stray tap and scroll", TouchGesturesTest::liftOneFingerWhileZooming);
        run("pinch zoom keeps working in trackpad mode without sending scroll", TouchGesturesTest::pinchInTrackpadMode);
        run("disabling zoom mid-gesture ends zoom cleanly", TouchGesturesTest::disableZoomMidGesture);
        run("staggered two-finger scroll never triggers zoom", TouchGesturesTest::staggeredTwoFingerScrollDoesNotZoom);
        run("uneven parallel two-finger scroll never triggers zoom", TouchGesturesTest::unevenParallelScrollDoesNotZoom);
        run("close-together two-finger scroll never stalls or zooms", TouchGesturesTest::closeTogetherScrollDoesNotZoomOrBlock);
        run("tracked three-finger swipe follows the fingers and reports the release", TouchGesturesTest::trackedSwipeFollowsFingers);
        run("tracked swipe keeps the axis it began on", TouchGesturesTest::trackedSwipeKeepsAxis);
        run("tracked swipe ends when a finger lifts, at rest without speed", TouchGesturesTest::trackedSwipeEndsOnLiftAtRest);
        run("tracked swipe is cancelled with the touch and when tracking stops", TouchGesturesTest::trackedSwipeCancelled);
        run("three-finger tap still toggles the HUD with tracking on", TouchGesturesTest::trackedSwipeTapStillToggles);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " gesture tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    // ---- One finger ----

    static void tap() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.move(30, 0, 104, 103); // inside the slop
        f.up(80, 0);
        f.expect("move 100,100", "down L 100,100", "up L 100,100");
        assertEq(f.gestures.nextDeadline(), -1L, "no deadline once lifted");
    }

    static void doubleTap() {
        Fixture f = new Fixture();
        f.down(0, 0, 300, 200);
        f.up(70, 0);
        f.down(180, 0, 303, 202);
        f.up(250, 0);
        f.expect("move 300,200", "down L 300,200", "up L 300,200", "move 303,202", "down L 303,202", "up L 303,202");
    }

    static void drag() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.move(10, 0, 105, 100);
        f.expect("move 100,100");
        f.move(20, 0, 115, 100); // past the slop
        assertEq(f.gestures.nextDeadline(), -1L, "a drag cancels the long press");
        f.move(30, 0, 150, 120);
        f.move(35, 0, 150, 120); // no change: nothing sent
        f.up(40, 0);
        f.expect("move 100,100", "down L 100,100", "move 115,100", "move 150,120", "up L 150,120");
    }

    static void dragSeenAtLift() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.set(0, 200, 100).up(50, 0);
        f.expect("move 100,100", "down L 100,100", "move 200,100", "up L 200,100");
    }

    static void longPress() {
        Fixture f = new Fixture();
        f.down(1_000, 0, 300, 200);
        assertEq(f.gestures.nextDeadline(), 1_500L, "deadline");
        f.gestures.onDeadline(1_499);
        f.expect("move 300,200");
        f.gestures.onDeadline(1_500);
        f.expect("move 300,200", "haptic", "down R 300,200", "up R 300,200");
        assertEq(f.gestures.nextDeadline(), -1L, "fires once");
        f.move(1_600, 0, 400, 300);
        f.add(1_650, 1, 600, 300);
        f.lift(1_700, 1);
        f.up(1_750, 0);
        f.expect("move 300,200", "haptic", "down R 300,200", "up R 300,200");
    }

    static void lateLongPress() {
        Fixture f = new Fixture();
        f.down(0, 0, 300, 200);
        f.move(520, 0, 360, 200); // the timer never ran; the finger moved after the deadline
        f.up(560, 0);
        f.expect("move 300,200", "haptic", "down R 300,200", "up R 300,200");
    }

    // ---- Several fingers ----

    static void twoFingerTap() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.add(30, 1, 300, 100);
        assertEq(f.gestures.nextDeadline(), -1L, "no long press with two fingers");
        f.move(50, 1, 303, 102);
        f.lift(90, 0);
        f.up(100, 1);
        f.expect("move 100,100", "down R 200,100", "up R 200,100");
    }

    static void slowTwoFingerTouch() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.add(30, 1, 300, 100);
        f.lift(690, 0);
        f.up(700, 1);
        f.expect("move 100,100");
    }

    static void threeFingerTap() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.add(20, 1, 200, 100);
        f.add(40, 2, 300, 100);
        f.lift(100, 1);
        f.lift(110, 0);
        f.up(120, 2);
        f.expect("move 100,100", "hud");
    }

    static void threeFingerSwipes() {
        float[][] dirs = {{0, -50}, {0, 50}, {-50, 0}, {50, 0}};
        String[] names = {"UP", "DOWN", "LEFT", "RIGHT"};
        for (int d = 0; d < dirs.length; d++) {
            Fixture f = new Fixture();
            f.down(0, 0, 400, 250);
            f.add(10, 1, 500, 250);
            f.add(20, 2, 600, 250);
            f.moveAll(40, dirs[d][0] / 2f, dirs[d][1] / 2f); // 25 px: under 40 px threshold
            f.expect("move 400,250");
            f.moveAll(60, dirs[d][0] / 2f, dirs[d][1] / 2f); // 50 px: fires swipe once
            f.moveAll(80, dirs[d][0], dirs[d][1]); // continuing drag does not fire again
            f.lift(100, 2);
            f.lift(110, 1);
            f.up(120, 0);
            f.expect("move 400,250", "swipe 3 " + names[d] + " 500,250");
        }
    }

    static void threeFingerSwipeDominantAxis() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.moveAll(40, -50, -30); // mostly left
        f.lift(80, 2);
        f.lift(90, 1);
        f.up(100, 0);
        f.expect("move 400,250", "swipe 3 LEFT 500,250");
    }

    static void threeFingerShortMove() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.moveAll(40, 0, -25); // past slop (10) so not a tap, below swipe threshold (40)
        f.lift(80, 2);
        f.lift(90, 1);
        f.up(100, 0);
        f.expect("move 400,250");
    }

    static void threeFingerPinch() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.set(0, 340, 250).set(2, 660, 250).moveEvent(40); // centroid stays at (500,250)
        f.lift(80, 2);
        f.lift(90, 1);
        f.up(100, 0);
        f.expect("move 400,250");
    }

    static void twoFingerScroll() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 200);
        f.add(10, 1, 600, 200);
        f.moveAll(20, 0, 6);
        f.expect("move 400,200");
        f.moveAll(30, 0, 6); // 12 px: past the slop
        f.moveAll(40, -5, 20);
        f.lift(200, 1);
        f.up(210, 0);
        f.expect("move 400,200", "scroll BEGAN", "scroll CHANGED", "scroll ENDED");
        int[] began = f.sink.scrolls.get(0);
        assertEq(began[1], 0, "began dx");
        assertEq(began[2], wire(12, H), "began carries the travel so far");
        assertEq(px(began[3], W) + "," + px(began[4], H), "500,212", "scroll happens under the fingers");
        int[] changed = f.sink.scrolls.get(1);
        assertEq(changed[1], wire(-5, W), "dx follows the fingers");
        assertEq(changed[2], wire(32, H) - wire(12, H), "dy follows the fingers");
        int[] ended = f.sink.scrolls.get(2);
        assertEq(ended[1] + "," + ended[2], "0,0", "ended carries nothing new");
        check(!f.gestures.isAnimating(), "no glide after resting");
    }

    static void liftOneFingerWhileScrolling() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 200);
        f.add(10, 1, 600, 200);
        f.moveAll(20, 0, 20);
        f.lift(30, 1); // the centroid jumps 100 px to finger 0: must not scroll
        f.move(40, 0, 400, 230);
        f.up(200, 0);
        f.expect("move 400,200", "scroll BEGAN", "scroll CHANGED", "scroll ENDED");
        int[] changed = f.sink.scrolls.get(1);
        assertEq(changed[1], 0, "no sideways jump");
        assertEq(changed[2], wire(30, H) - wire(20, H), "the remaining finger scrolls");
    }

    static void flickGlides() {
        Fixture f = flick();
        check(f.gestures.isAnimating(), "a flick glides");
        long t = 72;
        int frames = 0;
        while (f.gestures.isAnimating() && frames < 1_000) {
            t += 16;
            frames++;
            f.gestures.onFrame(t);
        }
        check(!f.gestures.isAnimating(), "the glide ends");
        List<int[]> glide = f.glideEvents();
        assertEq(glide.get(0)[0], Protocol.SCROLL_MOMENTUM_BEGAN, "first glide event");
        assertEq(glide.get(glide.size() - 1)[0], Protocol.SCROLL_MOMENTUM_ENDED, "last glide event");
        int[] last = glide.get(glide.size() - 1);
        assertEq(last[1] + "," + last[2], "0,0", "momentum end carries nothing new");
        long total = 0;
        for (int i = 0; i < glide.size() - 1; i++) {
            int[] e = glide.get(i);
            assertEq(e[1], 0, "glide stays vertical");
            check(e[2] <= 0, "glide keeps the fingers' direction (up)");
            if (i > 0) {
                assertEq(e[0], Protocol.SCROLL_MOMENTUM, "glide phase");
                int previous = glide.get(i - 1)[2];
                check(e[2] >= previous - 1, "glide slows down: " + e[2] + " after " + previous);
            }
            total += e[2];
        }
        // 2 px/ms with a 0.998/ms decay glides about v / -ln(0.998) = 999 px before it stops.
        double distance = -total / (double) Protocol.INPUT_FULL_SCALE * H;
        check(distance > 950 && distance < 1_010, "glide distance " + distance + " px");
        check(t - 72 < TouchGestures.MAX_GLIDE_MS + 50, "glide length " + (t - 72) + " ms");
    }

    static void restBeforeLift() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 400);
        f.add(5, 1, 600, 400);
        for (int i = 1; i <= 6; i++) f.moveAll(5 + 10 * i, 0, -20);
        f.lift(140, 1);
        f.up(145, 0);
        check(!f.gestures.isAnimating(), "no glide after an 80 ms rest");
    }

    static void touchStopsGlide() {
        Fixture f = flick();
        f.gestures.onFrame(88);
        int before = f.sink.log.size();
        f.down(100, 0, 100, 100);
        check(!f.gestures.isAnimating(), "touch stops the glide");
        f.up(140, 0);
        assertEq(f.sink.log.subList(before, f.sink.log.size()), Arrays.asList("scroll MOMENTUM_ENDED", "move 100,100"),
                "stopping tap does not click");
        f.down(400, 0, 100, 100);
        f.up(450, 0);
        assertEq(f.sink.log.subList(f.sink.log.size() - 2, f.sink.log.size()), Arrays.asList("down L 100,100", "up L 100,100"),
                "the next tap clicks");
    }

    static void pinch() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 250);
        f.add(10, 1, 600, 250);
        f.set(0, 350, 250).set(1, 650, 250).moveEvent(30);
        f.set(0, 300, 252).set(1, 700, 248).moveEvent(40);
        f.lift(90, 1);
        f.up(100, 0);
        f.expect("move 400,250");
    }

    static void secondFingerDuringDrag() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.move(10, 0, 130, 100);
        f.add(20, 1, 500, 300);
        f.set(0, 140, 100).set(1, 520, 300).moveEvent(30);
        f.lift(40, 0);
        f.move(50, 1, 560, 300);
        f.up(60, 1);
        f.expect("move 100,100", "down L 100,100", "move 130,100", "move 140,100", "up L 140,100");
    }

    static void cancel() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.move(10, 0, 150, 100);
        f.cancelEvent(20);
        f.expect("move 100,100", "down L 100,100", "move 150,100", "up L 150,100");

        Fixture g = new Fixture();
        g.down(0, 0, 400, 200);
        g.add(10, 1, 600, 200);
        g.moveAll(20, 0, 30);
        g.gestures.cancel();
        g.expect("move 400,200", "scroll BEGAN", "scroll ENDED");
        g.down(100, 0, 100, 100);
        g.up(150, 0);
        g.expect("move 400,200", "scroll BEGAN", "scroll ENDED", "move 100,100", "down L 100,100", "up L 100,100");
    }

    static void missingUp() {
        Fixture f = new Fixture();
        f.down(0, 0, 100, 100);
        f.move(10, 0, 150, 100);
        f.down(50, 0, 300, 300); // a fresh ACTION_DOWN, no UP before it
        f.expect("move 100,100", "down L 100,100", "move 150,100", "up L 150,100", "move 300,300");
    }

    static void noDrift() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 100);
        f.add(1, 1, 600, 100);
        for (int i = 1; i <= 300; i++) f.moveAll(1 + i, 0, 0.37f);
        f.lift(2_000, 1);
        f.up(2_001, 0);
        long sum = 0;
        for (int[] e : f.sink.scrolls) sum += e[2];
        float travelled = f.fingerY(0) - 100;
        long expected = Math.round(travelled / H * Protocol.INPUT_FULL_SCALE);
        check(Math.abs(sum - expected) <= 1, "sum " + sum + " vs " + expected + " wire units for " + travelled + " px");
    }

    /** Two fingers flick up at 2 px/ms and lift 7 ms after the last movement. */
    static Fixture flick() {
        Fixture f = new Fixture();
        f.down(0, 0, 400, 400);
        f.add(5, 1, 600, 400);
        for (int i = 1; i <= 6; i++) f.moveAll(5 + 10 * i, 0, -20);
        f.lift(70, 1);
        f.up(72, 0);
        f.expect("move 400,400", "scroll BEGAN", "scroll CHANGED", "scroll CHANGED", "scroll CHANGED", "scroll CHANGED",
                "scroll CHANGED", "scroll ENDED");
        return f;
    }

    static void trackpadMoveRelative() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 500, 250);
        f.move(10, 0, 505, 250); // inside slop
        f.expect(); // cursor never jumps on touch down
        f.move(40, 0, 520, 260); // past 35 ms grace: 20,10
        f.move(55, 0, 550, 250); // +30,-10 more
        f.up(70, 0);
        f.expect("moveRel 20,10", "moveRel 30,-10");
    }

    static void trackpadTapAndDoubleTap() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 500, 250);
        f.up(60, 0);
        f.down(160, 0, 505, 252);
        f.up(220, 0);
        f.expect("downHere L", "upHere L", "downHere L", "upHere L");
    }

    static void trackpadTapAndDrag() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 200);
        f.up(60, 0); // first tap
        f.down(410, 0, 402, 201); // 350 ms gap: comfortable on a 7" tablet with Wi-Fi latency
        assertEq(f.gestures.nextDeadline(), -1L, "long press suppressed while tap-drag armed");
        f.move(430, 0, 430, 221); // drag starts at current cursor with clickState=1
        f.move(450, 0, 460, 221);
        f.up(470, 0);
        f.expect("downHere L", "upHere L", "dragHaptic", "downDragHere L", "moveRel 28,20", "moveRel 30,0", "upHere L");
    }

    static void trackpadRightClicks() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(1_000, 0, 500, 250);
        f.gestures.onDeadline(1_500);
        f.up(1_550, 0);
        f.expect("haptic", "downHere R", "upHere R");

        Fixture g = new Fixture(TouchGestures.MODE_TRACKPAD);
        g.down(0, 0, 300, 200);
        g.add(20, 1, 450, 200);
        g.lift(80, 1);
        g.up(90, 0);
        g.expect("downHere R", "upHere R");
    }

    static void trackpadScrollAtCursor() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 200);
        f.add(10, 1, 600, 200);
        f.moveAll(25, 0, 20);
        f.lift(200, 1);
        f.up(210, 0);
        f.expect("scroll BEGAN_AT_CURSOR", "scroll ENDED");
    }

    static void trackpadThreeFinger() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.lift(80, 2);
        f.lift(90, 1);
        f.up(100, 0);
        f.expect("hud");

        Fixture g = new Fixture(TouchGestures.MODE_TRACKPAD);
        g.down(0, 0, 400, 250);
        g.add(10, 1, 500, 250);
        g.add(20, 2, 600, 250);
        g.moveAll(40, 60, 0);
        g.lift(80, 2);
        g.lift(90, 1);
        g.up(100, 0);
        g.expect("swipe 3 RIGHT 500,250");
    }

    static void switchModeCancelsOpenDrag() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 200);
        f.up(60, 0);
        f.down(160, 0, 400, 200);
        f.move(180, 0, 440, 200);
        f.gestures.setMode(TouchGestures.MODE_TOUCH);
        f.expect("downHere L", "upHere L", "dragHaptic", "downDragHere L", "moveRel 40,0", "upHere L");
        assertEq(f.gestures.getMode(), TouchGestures.MODE_TOUCH, "mode switched");
    }

    static void trackpadNoDrift() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 100, 100);
        for (int i = 1; i <= 300; i++) f.move(i, 0, 100 + i * 0.37f, 100);
        f.up(350, 0);
        long sum = 0;
        for (int[] e : f.sink.relMoves) sum += e[0];
        long expected = Math.round((300 * 0.37f) / W * Protocol.INPUT_FULL_SCALE);
        check(Math.abs(sum - expected) <= 1, "sum " + sum + " vs " + expected);
    }

    static void staggeredTwoFingerScroll() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 200);
        f.move(40, 0, 400, 215); // slipped past slop AND grace before finger 2 landed
        f.add(50, 1, 600, 215);
        f.moveAll(65, 0, 20);
        f.lift(150, 1);
        f.up(160, 0);
        f.expect("moveRel 0,15", "scroll BEGAN_AT_CURSOR", "scroll ENDED");
    }

    static void staggeredTwoFingerInsideGrace() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 200);
        f.move(12, 0, 400, 214); // 14 px within 35 ms grace: held, no cursor jerk
        f.expect();
        f.add(24, 1, 600, 214);
        f.moveAll(36, 0, 12); // > 6 px scroll threshold: immediately scrolls
        f.lift(120, 1);
        f.up(130, 0);
        f.expect("scroll BEGAN_AT_CURSOR", "scroll ENDED");
    }

    static void centroidJumpSpikeIgnored() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 200);
        f.add(10, 1, 600, 200);
        f.moveAll(25, 0, 15); // starts scrolling normally
        f.moveAll(35, 0, 300); // implausible single-sample digitizer teleport
        f.lift(100, 1);
        f.up(110, 0);
        assertEq(f.sink.scrolls.get(0)[2], wire(15, H), "began dy");
        assertEq(f.sink.scrolls.size(), 2, "spike dropped so only BEGAN and ENDED emitted");
    }

    static void staggeredThreeFingerSwipeFromMove() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 250);
        f.move(40, 0, 415, 250); // past slop AND grace -> MOVING_REL
        f.add(50, 1, 515, 250);
        f.add(60, 2, 615, 250);
        f.moveAll(75, 60, 0);
        f.lift(120, 2);
        f.lift(130, 1);
        f.up(140, 0);
        f.expect("moveRel 15,0", "swipe 3 RIGHT 515,250");
    }

    static void thirdFingerUpgradesScrollToSwipe() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.moveAll(25, 0, -20); // starts scrolling before finger 3 lands
        f.add(35, 2, 600, 230); // ends scroll, switches to 3-finger swipe
        f.moveAll(55, 0, -50);
        f.lift(95, 2);
        f.lift(105, 1);
        f.up(115, 0);
        f.expect("scroll BEGAN_AT_CURSOR", "scroll ENDED", "swipe 3 UP 500,230");
    }

    static void secondFingerDuringTrackpadDrag() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.down(0, 0, 400, 200);
        f.up(60, 0);
        f.down(160, 0, 400, 200);
        f.move(180, 0, 430, 200);
        f.add(190, 1, 700, 400); // accidental palm/thumb touch while dragging
        f.set(0, 460, 200).set(1, 710, 400).moveEvent(200);
        f.lift(210, 1);
        f.up(220, 0);
        f.expect("downHere L", "upHere L", "dragHaptic", "downDragHere L", "moveRel 30,0", "moveRel 30,0", "upHere L");
    }

    static void pinchZoomInAndOut() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 600, 250); // span = 200, focus = (500, 250)
        f.set(0, 392, 250).set(1, 608, 250).moveEvent(20); // span = 216 (+16 px < 18 px, 8% exact): tiny jitter
        f.set(0, 350, 250).set(1, 650, 250).moveEvent(30); // span = 300 (+100 px): zoom in 1.5x
        f.set(0, 320, 260).set(1, 620, 260).moveEvent(40); // span = 300, focus shifted (-30, +10): pan
        f.set(0, 400, 260).set(1, 550, 260).moveEvent(50); // span = 150: zoom out 0.5x
        f.lift(60, 1);
        f.up(70, 0);
        check(f.sink.scrolls.isEmpty(), "zoom never emits scroll");
        check(f.sink.zooms.size() == 3, "expected 3 zoom updates, got " + f.sink.zooms.size());
        assertNear(f.sink.zooms.get(0)[0], 1.5f, 0.01f, "first zoom factor");
        assertNear(f.sink.zooms.get(0)[1], 500f, 1f, "first focusX");
        assertNear(f.sink.zooms.get(0)[2], 250f, 1f, "first focusY");
        assertNear(f.sink.zooms.get(1)[0], 1.0f, 0.01f, "pan-only scale");
        assertNear(f.sink.zooms.get(1)[3], -30f, 1f, "pan dx");
        assertNear(f.sink.zooms.get(1)[4], 10f, 1f, "pan dy");
        assertNear(f.sink.zooms.get(2)[0], 0.5f, 0.01f, "zoom out factor");
        check(f.sink.zoomEnded == 1, "zoom ended once");
    }

    static void pinchDisabledIgnored() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(false);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 600, 250);
        f.set(0, 300, 250).set(1, 700, 250).moveEvent(30);
        f.lift(90, 1);
        f.up(100, 0);
        f.expect("move 400,250");
        check(f.sink.zooms.isEmpty(), "no zoom when disabled");
    }

    static void scrollBeatsSmallSpanJitter() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        f.down(0, 0, 400, 200);
        f.add(10, 1, 600, 200); // span = 200
        f.set(0, 391, 225).set(1, 609, 225).moveEvent(25); // centroid moved 25 px, span grew 18 px
        f.lift(80, 1);
        f.up(90, 0);
        check(f.sink.zooms.isEmpty(), "scroll should win over small span jitter");
        f.expect("move 400,200", "scroll BEGAN", "scroll ENDED");
    }

    static void pinchFiltersTinySpanAndSpikes() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        f.down(0, 0, 500, 250);
        f.add(10, 1, 515, 250); // span = 15 < 24 dp minimum
        f.set(0, 495, 250).set(1, 520, 250).moveEvent(20); // span = 25 (barely above min): becomes ref
        f.set(0, 400, 250).set(1, 600, 250).moveEvent(30); // span jumped 175 px -> ok (<180)
        f.set(0, 200, 250).set(1, 800, 250).moveEvent(40); // span jumped 400 px -> rejected spike
        f.lift(50, 1);
        f.up(60, 0);
        check(f.sink.zooms.size() == 1, "tiny initial span ignored and jump spike filtered, got " + f.sink.zooms.size());
    }

    static void liftOneFingerWhileZooming() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 600, 250);
        f.set(0, 320, 250).set(1, 680, 250).moveEvent(30);
        f.lift(40, 1);
        f.move(50, 0, 100, 100); // remaining finger moves wildly after lift
        f.up(60, 0);
        check(f.sink.scrolls.isEmpty(), "no stray scroll after lift");
        check(f.sink.zoomEnded == 1, "zoom ended cleanly on lift");
        f.expect("move 400,250", "zoom", "zoomEnd");
    }

    static void pinchInTrackpadMode() {
        Fixture f = new Fixture(TouchGestures.MODE_TRACKPAD);
        f.gestures.setZoomEnabled(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 600, 250);
        f.set(0, 300, 250).set(1, 700, 250).moveEvent(30);
        f.lift(60, 1);
        f.up(70, 0);
        f.expect("zoom", "zoomEnd");
        check(f.sink.scrolls.isEmpty(), "no scroll in trackpad zoom");
    }

    static void disableZoomMidGesture() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 600, 250);
        f.set(0, 300, 250).set(1, 700, 250).moveEvent(30);
        f.gestures.setZoomEnabled(false);
        f.set(0, 200, 250).set(1, 800, 250).moveEvent(40);
        f.lift(50, 1);
        f.up(60, 0);
        f.expect("move 400,250", "zoom", "zoomEnd");
    }

    static void staggeredTwoFingerScrollDoesNotZoom() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        // Vertically stacked fingers: finger 0 starts moving up while finger 1 lags briefly.
        f.down(0, 0, 500, 300);
        f.add(10, 1, 500, 420); // span = 120
        f.move(25, 0, 500, 270); // delta span = +30 (> 18), centroid moved -15 -> must NOT zoom!
        f.moveAll(40, 0, -25);
        f.lift(80, 1);
        f.up(90, 0);
        check(f.sink.zooms.isEmpty(), "staggered scroll must never zoom, got " + f.sink.zooms.size());
        f.expect("move 500,300", "scroll BEGAN", "scroll CHANGED", "scroll ENDED");
    }

    static void unevenParallelScrollDoesNotZoom() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        // Both fingers slide up in the same direction, one faster than the other.
        f.down(0, 0, 500, 300);
        f.add(10, 1, 500, 400); // span = 100
        f.set(0, 500, 240).set(1, 500, 380).moveEvent(25); // v0 = (0,-60), v1 = (0,-20): same direction
        f.lift(80, 1);
        f.up(90, 0);
        check(f.sink.zooms.isEmpty(), "uneven parallel scroll must never zoom");
        f.expect("move 500,300", "scroll BEGAN", "scroll ENDED");
    }

    static void closeTogetherScrollDoesNotZoomOrBlock() {
        Fixture f = new Fixture();
        f.gestures.setZoomEnabled(true);
        f.down(0, 0, 500, 300);
        f.add(10, 1, 515, 300); // span = 15 (< 24 min span)
        f.set(0, 490, 280).set(1, 520, 280).moveEvent(25); // span grew to 30, centroid moved up 20 px
        f.lift(80, 1);
        f.up(90, 0);
        check(f.sink.zooms.isEmpty(), "close-together scroll must never zoom");
        f.expect("move 500,300", "scroll BEGAN", "scroll ENDED");
    }

    static void trackedSwipeFollowsFingers() {
        Fixture f = new Fixture();
        f.gestures.setSwipeTracking(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.moveAll(30, -10, 0); // under the 14 px start
        f.expect("move 400,250");
        f.moveAll(40, -10, 0); // 20 px: begins, carrying the travel so far
        f.moveAll(50, -40, 0);
        f.moveAll(60, -40, 0);
        f.moveAll(70, 0, 0.4f); // across the axis: no new travel, nothing sent
        f.lift(75, 2);
        f.lift(80, 1);
        f.up(85, 0);
        f.expect("move 400,250", "track BEGAN H -20 at 500,250", "track CHANGED H -60 at 500,250",
                "track CHANGED H -100 at 500,250", "track ENDED H -100 at 500,250");
        int[] end = f.sink.tracks.get(f.sink.tracks.size() - 1);
        // About 40 px per 10 ms leftwards = 4000 px/s = 4 widths per second.
        check(end[3] < -2 * Protocol.INPUT_FULL_SCALE, "release speed leftwards, was " + end[3]);
        check(f.sink.log.stream().noneMatch(l -> l.startsWith("swipe")), "no one-shot swipe while tracking");
    }

    static void trackedSwipeKeepsAxis() {
        Fixture f = new Fixture();
        f.gestures.setSwipeTracking(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.moveAll(30, 3, -20); // mostly up: vertical
        f.moveAll(40, 60, -10); // now mostly sideways, still vertical
        f.lift(200, 2);
        f.lift(210, 1);
        f.up(220, 0);
        f.expect("move 400,250", "track BEGAN V -20 at 500,250", "track CHANGED V -30 at 500,250",
                "track ENDED V -30 at 500,250");
    }

    static void trackedSwipeEndsOnLiftAtRest() {
        Fixture f = new Fixture();
        f.gestures.setSwipeTracking(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.moveAll(30, 0, 30);
        f.lift(400, 2); // rested 370 ms: ends there, no speed
        f.moveAll(410, 0, 50); // the two fingers left do nothing more
        f.lift(420, 1);
        f.up(430, 0);
        f.expect("move 400,250", "track BEGAN V 30 at 500,250", "track ENDED V 30 at 500,250");
        assertEq(f.sink.tracks.get(1)[3], 0, "no speed after resting");
    }

    static void trackedSwipeCancelled() {
        Fixture f = new Fixture();
        f.gestures.setSwipeTracking(true);
        f.down(0, 0, 400, 250);
        f.add(10, 1, 500, 250);
        f.add(20, 2, 600, 250);
        f.moveAll(30, 30, 0);
        f.gestures.cancel();
        f.expect("move 400,250", "track BEGAN H 30 at 500,250", "track CANCELLED H 30 at 500,250");

        Fixture g = new Fixture();
        g.gestures.setSwipeTracking(true);
        g.down(0, 0, 400, 250);
        g.add(10, 1, 500, 250);
        g.add(20, 2, 600, 250);
        g.moveAll(30, 30, 0);
        g.gestures.setSwipeTracking(false); // a new host without tracking: snap back, then nothing
        g.moveAll(40, 60, 0);
        g.lift(50, 2);
        g.lift(60, 1);
        g.up(70, 0);
        g.expect("move 400,250", "track BEGAN H 30 at 500,250", "track CANCELLED H 30 at 500,250");
    }

    static void trackedSwipeTapStillToggles() {
        Fixture f = new Fixture();
        f.gestures.setSwipeTracking(true);
        f.down(0, 0, 400, 250);
        f.add(20, 1, 500, 250);
        f.add(40, 2, 600, 250);
        f.lift(100, 1);
        f.lift(110, 2);
        f.up(120, 0);
        f.expect("move 400,250", "hud");
    }

    static void assertNear(float actual, float expected, float eps, String message) {
        if (Math.abs(actual - expected) > eps) {
            fail(message + ": expected <" + expected + "> +- " + eps + " but was <" + actual + ">");
        }
    }

    // ---- Fixture ----

    static final class Recorder implements TouchGestures.Sink {
        final List<String> log = new ArrayList<>();
        final List<int[]> scrolls = new ArrayList<>();
        final List<int[]> relMoves = new ArrayList<>();
        final List<float[]> zooms = new ArrayList<>();
        final List<int[]> tracks = new ArrayList<>();
        int zoomEnded;

        @Override
        public void swipeTrack(int phase, int axis, int travel, int velocity, int x, int y) {
            tracks.add(new int[] {phase, axis, travel, velocity, x, y});
            String[] phases = {"?", "BEGAN", "CHANGED", "ENDED", "CANCELLED"};
            int size = axis == Protocol.SWIPE_AXIS_HORIZONTAL ? W : H;
            log.add("track " + phases[phase] + " " + (axis == Protocol.SWIPE_AXIS_HORIZONTAL ? "H" : "V") + " "
                    + px(travel, size) + " at " + px(x, W) + "," + px(y, H));
        }

        @Override
        public void pointer(int action, int button, int x, int y) {
            String which = action == Protocol.POINTER_MOVE ? "" : button == Protocol.BUTTON_LEFT ? " L" : " R";
            if (action == Protocol.POINTER_DOWN_HERE) {
                log.add("downHere" + which);
            } else if (action == Protocol.POINTER_UP_HERE) {
                log.add("upHere" + which);
            } else if (action == Protocol.POINTER_DOWN_DRAG_HERE) {
                log.add("downDragHere" + which);
            } else {
                String name = action == Protocol.POINTER_MOVE ? "move" : action == Protocol.POINTER_DOWN ? "down" : "up";
                log.add(name + which + " " + px(x, W) + "," + px(y, H));
            }
        }

        @Override
        public void moveRel(int dx, int dy) {
            relMoves.add(new int[] {dx, dy});
            log.add("moveRel " + px(dx, W) + "," + px(dy, H));
        }

        @Override
        public void scroll(int phase, int dx, int dy, int x, int y) {
            scrolls.add(new int[] {phase, dx, dy, x, y});
            log.add("scroll " + PHASES[phase]);
        }

        @Override
        public void swipe(int fingers, int direction, int x, int y) {
            log.add("swipe " + fingers + " " + SWIPES[direction] + " " + px(x, W) + "," + px(y, H));
        }

        @Override
        public void toggleHud() {
            log.add("hud");
        }

        @Override
        public void longPressed() {
            log.add("haptic");
        }

        @Override
        public void dragStarted() {
            log.add("dragHaptic");
        }

        @Override
        public void pinchZoom(float scaleFactor, float focusX, float focusY, float panDx, float panDy) {
            zooms.add(new float[] {scaleFactor, focusX, focusY, panDx, panDy});
            log.add("zoom");
        }

        @Override
        public void pinchZoomEnd() {
            zoomEnded++;
            log.add("zoomEnd");
        }
    }

    private static final String[] PHASES = {"?", "BEGAN", "CHANGED", "ENDED", "MOMENTUM_BEGAN", "MOMENTUM", "MOMENTUM_ENDED", "BEGAN_AT_CURSOR"};
    private static final String[] SWIPES = {"?", "UP", "DOWN", "LEFT", "RIGHT"};

    /** Keeps the fingers on the glass and turns each step into the MotionEvent Android would send. */
    static final class Fixture {
        final Recorder sink = new Recorder();
        final TouchGestures gestures = new TouchGestures(sink, SLOP, LONG_PRESS_MS, 1f);
        private final List<int[]> ids = new ArrayList<>();
        private final List<float[]> positions = new ArrayList<>();

        Fixture() {
            this(TouchGestures.MODE_TOUCH);
        }

        Fixture(int mode) {
            gestures.setViewSize(W, H);
            gestures.setMode(mode);
        }

        void down(long t, int id, float x, float y) {
            ids.clear();
            positions.clear();
            ids.add(new int[] {id});
            positions.add(new float[] {x, y});
            send(TouchGestures.ACTION_DOWN, 0, t);
        }

        void add(long t, int id, float x, float y) {
            ids.add(new int[] {id});
            positions.add(new float[] {x, y});
            send(TouchGestures.ACTION_POINTER_DOWN, ids.size() - 1, t);
        }

        Fixture set(int id, float x, float y) {
            float[] p = positions.get(index(id));
            p[0] = x;
            p[1] = y;
            return this;
        }

        void moveEvent(long t) {
            send(TouchGestures.ACTION_MOVE, 0, t);
        }

        void move(long t, int id, float x, float y) {
            set(id, x, y).moveEvent(t);
        }

        void moveAll(long t, float dx, float dy) {
            for (float[] p : positions) {
                p[0] += dx;
                p[1] += dy;
            }
            moveEvent(t);
        }

        /** A finger lifts while others stay (ACTION_POINTER_UP). */
        void lift(long t, int id) {
            int i = index(id);
            send(TouchGestures.ACTION_POINTER_UP, i, t);
            ids.remove(i);
            positions.remove(i);
        }

        /** The last finger lifts (ACTION_UP). */
        void up(long t, int id) {
            if (ids.size() != 1 || ids.get(0)[0] != id) throw new IllegalStateException("up with other fingers down");
            send(TouchGestures.ACTION_UP, 0, t);
            ids.clear();
            positions.clear();
        }

        void cancelEvent(long t) {
            send(TouchGestures.ACTION_CANCEL, 0, t);
            ids.clear();
            positions.clear();
        }

        float fingerY(int id) {
            return positions.isEmpty() ? lastY : positions.get(index(id))[1];
        }

        private float lastY;

        void expect(String... events) {
            assertEq(sink.log, Arrays.asList(events), "events");
        }

        List<int[]> glideEvents() {
            List<int[]> out = new ArrayList<>();
            for (int[] e : sink.scrolls) {
                if (e[0] >= Protocol.SCROLL_MOMENTUM_BEGAN) out.add(e);
            }
            return out;
        }

        private int index(int id) {
            for (int i = 0; i < ids.size(); i++) {
                if (ids.get(i)[0] == id) return i;
            }
            throw new IllegalArgumentException("finger " + id + " is not down");
        }

        private void send(int action, int actionIndex, long t) {
            int n = ids.size();
            int[] eventIds = new int[n];
            float[] xs = new float[n];
            float[] ys = new float[n];
            for (int i = 0; i < n; i++) {
                eventIds[i] = ids.get(i)[0];
                xs[i] = positions.get(i)[0];
                ys[i] = positions.get(i)[1];
            }
            if (n > 0) lastY = ys[0];
            gestures.onTouch(action, actionIndex, n, eventIds, xs, ys, t);
        }
    }

    static long px(int wire, int size) {
        return Math.round(wire / (double) Protocol.INPUT_FULL_SCALE * size);
    }

    static int wire(float px, int size) {
        return (int) Math.round(px / (double) size * Protocol.INPUT_FULL_SCALE);
    }

    // ---- Harness ----

    interface TestBody {
        void run() throws Exception;
    }

    static void run(String name, TestBody body) {
        try {
            body.run();
            passed++;
            System.out.println("  ok   " + name);
        } catch (Throwable t) {
            failures.add(name + ": " + t);
            System.out.println("  FAIL " + name + ": " + t);
        }
    }

    static void fail(String message) {
        throw new AssertionError(message);
    }

    static void check(boolean condition, String message) {
        if (!condition) fail(message);
    }

    static void assertEq(Object actual, Object expected, String message) {
        if (actual == null ? expected != null : !actual.equals(expected)) {
            fail(message + ": expected <" + expected + "> but was <" + actual + ">");
        }
    }

    private TouchGesturesTest() {}
}
