import android.os.SystemClock;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.List;

/**
 * Plays multi-finger gestures on the tablet as real touchscreen MotionEvents, which
 * {@code adb shell input} cannot do (it has one finger). Run by touch-probe.sh through
 * app_process, as the shell user, which may inject input.
 *
 * <pre>
 * app_process / TouchProbe [dtap | tap2 | tap3 | scroll | flick | pinch | swipe3u | swipe3d | swipe3l | swipe3r | swipe3 | all
 *                            | tap:X,Y | scroll:Y,DY | swipe3:DX,DY,MS,HOLD
 *                            | wheel:X,Y,NOTCHES | rclick:X,Y | combo]
 * </pre>
 * wheel, rclick and combo stand in for a Bluetooth mouse and keyboard: a mouse wheel, a right
 * click, and Ctrl+C / Ctrl+Shift+Left typed with modifiers held (which {@code adb shell input} cannot do).
 * <pre>
 * </pre>
 *
 * Against a host started with --test-pattern, the host's log then shows what each gesture did
 * (touches are only logged there, never sent to macOS).
 */
public final class TouchProbe {
    private static final int INJECT_WAIT_FOR_FINISH = 2;

    private static Object inputManager;
    private static Method inject;

    public static void main(String[] args) throws Exception {
        Class<?> managerClass = Class.forName("android.hardware.input.InputManager");
        inputManager = managerClass.getMethod("getInstance").invoke(null);
        inject = managerClass.getMethod("injectInputEvent", InputEvent.class, int.class);

        String which = args.length > 0 ? args[0] : "all";
        boolean all = which.equals("all");
        if (all || which.equals("dtap")) doubleTap();
        if (all || which.equals("tap2")) twoFingerTap();
        if (all || which.equals("scroll")) scroll();
        if (all || which.equals("flick")) flick();
        if (all || which.equals("pinch")) pinch();
        if (all || which.equals("tap3")) threeFingerTap();
        if (which.equals("swipe3") || which.equals("swipe3u")) threeFingerSwipe("up", 0, -25);
        if (which.equals("swipe3") || which.equals("swipe3d")) threeFingerSwipe("down", 0, 25);
        if (which.equals("swipe3") || which.equals("swipe3l")) threeFingerSwipe("left", -25, 0);
        if (which.equals("swipe3") || which.equals("swipe3r")) threeFingerSwipe("right", 25, 0);
        if (which.startsWith("tap:")) tapAt(which.substring(4).split(","));
        if (which.startsWith("scroll:")) scrollAt(which.substring(7).split(","));
        if (which.startsWith("swipe3:")) swipe3At(which.substring(7).split(","));
        if (which.startsWith("wheel:")) wheelAt(which.substring(6).split(","));
        if (which.startsWith("rclick:")) rightClickAt(which.substring(7).split(","));
        if (which.equals("combo")) keyCombos();
    }

    /** wheel:X,Y,NOTCHES — a mouse wheel turned NOTCHES notches (positive = away from the user) at (X, Y). */
    private static void wheelAt(String[] args) throws Exception {
        float x = Float.parseFloat(args[0]);
        float y = Float.parseFloat(args[1]);
        float notches = Float.parseFloat(args[2]);
        say("mouse wheel " + notches + " at (" + x + ", " + y + ")");
        long now = SystemClock.uptimeMillis();
        MotionEvent.PointerProperties[] props = {mousePointer()};
        MotionEvent.PointerCoords c = new MotionEvent.PointerCoords();
        c.x = x;
        c.y = y;
        c.setAxisValue(MotionEvent.AXIS_VSCROLL, notches);
        MotionEvent e = MotionEvent.obtain(now, now, MotionEvent.ACTION_SCROLL, 1, props,
                new MotionEvent.PointerCoords[] {c}, 0, 0, 1f, 1f, 0, 0, InputDevice.SOURCE_MOUSE, 0);
        send(e);
        pause(400);
    }

    /** rclick:X,Y — a mouse right click at (X, Y). */
    private static void rightClickAt(String[] args) throws Exception {
        float x = Float.parseFloat(args[0]);
        float y = Float.parseFloat(args[1]);
        say("mouse right click at (" + x + ", " + y + ")");
        long down = SystemClock.uptimeMillis();
        mouse(down, MotionEvent.ACTION_DOWN, x, y, MotionEvent.BUTTON_SECONDARY);
        pause(60);
        mouse(down, MotionEvent.ACTION_UP, x, y, 0);
        pause(400);
    }

    private static void mouse(long downTime, int action, float x, float y, int buttons) throws Exception {
        MotionEvent.PointerCoords c = new MotionEvent.PointerCoords();
        c.x = x;
        c.y = y;
        c.pressure = 1f;
        MotionEvent e = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), action, 1,
                new MotionEvent.PointerProperties[] {mousePointer()}, new MotionEvent.PointerCoords[] {c},
                0, buttons, 1f, 1f, 0, 0, InputDevice.SOURCE_MOUSE, 0);
        send(e);
    }

    private static MotionEvent.PointerProperties mousePointer() {
        MotionEvent.PointerProperties p = new MotionEvent.PointerProperties();
        p.id = 0;
        p.toolType = MotionEvent.TOOL_TYPE_MOUSE;
        return p;
    }

    /**
     * combo — Ctrl+C, then Ctrl+Shift+Left, keys held the way a keyboard holds them. With the app's
     * default Ctrl ↔ ⌘ swap the host sees ⌘C and ⌘⇧←. (Not Meta+C: Android 7 opens Contacts.)
     */
    private static void keyCombos() throws Exception {
        say("Ctrl+C");
        int ctrl = KeyEvent.META_CTRL_ON | KeyEvent.META_CTRL_LEFT_ON;
        key(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_CTRL_LEFT, ctrl);
        key(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_C, ctrl);
        key(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_C, ctrl);
        key(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_CTRL_LEFT, 0);
        pause(300);
        say("Ctrl+Shift+Left");
        int both = ctrl | KeyEvent.META_SHIFT_ON | KeyEvent.META_SHIFT_LEFT_ON;
        key(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_CTRL_LEFT, ctrl);
        key(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_SHIFT_LEFT, both);
        key(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DPAD_LEFT, both);
        key(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_DPAD_LEFT, both);
        key(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_SHIFT_LEFT, ctrl);
        key(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_CTRL_LEFT, 0);
        pause(400);
    }

    private static void key(int action, int code, int metaState) throws Exception {
        long now = SystemClock.uptimeMillis();
        send(new KeyEvent(now, now, action, code, 0, metaState, KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0,
                InputDevice.SOURCE_KEYBOARD));
        pause(30);
    }

    /** swipe3:DX,DY,MS,HOLD — three fingers travel (DX, DY) px in MS ms, rest HOLD ms, then lift. */
    private static void swipe3At(String[] args) throws Exception {
        float dx = Float.parseFloat(args[0]);
        float dy = Float.parseFloat(args[1]);
        int ms = Integer.parseInt(args[2]);
        int hold = args.length > 3 ? Integer.parseInt(args[3]) : 0;
        say("swipe3 by (" + dx + ", " + dy + ") in " + ms + " ms, rest " + hold + " ms");
        Touch t = new Touch();
        t.down(500, 400);
        t.pause(15);
        t.down(640, 400);
        t.pause(15);
        t.down(780, 400);
        int steps = Math.max(1, ms / 16);
        for (int i = 0; i < steps; i++) {
            t.pause(16);
            t.moveAll(dx / steps, dy / steps);
        }
        t.pause(Math.max(5, hold));
        t.up(2);
        t.up(1);
        t.up(0);
        pause(900);
    }

    /** tap:X,Y — one finger taps (X, Y). */
    private static void tapAt(String[] xy) throws Exception {
        float x = Float.parseFloat(xy[0]);
        float y = Float.parseFloat(xy[1]);
        say("tap at (" + x + ", " + y + ")");
        Touch t = new Touch();
        t.down(x, y);
        t.pause(60);
        t.up(0);
        pause(500);
    }

    /** scroll:Y,DY — two fingers 200 px apart around x=640 start at Y and travel DY slowly, then lift. */
    private static void scrollAt(String[] args) throws Exception {
        float y = Float.parseFloat(args[0]);
        float dy = Float.parseFloat(args[1]);
        say("scroll from y=" + y + " by " + dy + " px");
        Touch t = new Touch();
        t.down(540, y);
        t.pause(20);
        t.down(740, y);
        int steps = 30;
        for (int i = 0; i < steps; i++) {
            t.pause(16);
            t.moveAll(0, dy / steps);
        }
        t.pause(200);
        t.up(1);
        t.pause(10);
        t.up(0);
        pause(800);
    }

    /** Two quick taps at (640, 400): a double click on the Mac (or the HUD when touch is off). */
    private static void doubleTap() throws Exception {
        say("dtap: double tap at (640, 400)");
        for (int i = 0; i < 2; i++) {
            Touch t = new Touch();
            t.down(640, 400);
            t.pause(60);
            t.up(0);
            pause(120);
        }
        pause(800);
    }

    /** Right click between the fingers, at (360, 300). */
    private static void twoFingerTap() throws Exception {
        say("tap2: two-finger tap at (300, 300) + (420, 300)");
        Touch t = new Touch();
        t.down(300, 300);
        t.pause(30);
        t.down(420, 300);
        t.pause(80);
        t.up(0);
        t.pause(10);
        t.up(0);
        pause(800);
    }

    /** Two fingers move up 300 px in 0.5 s, rest, lift: scroll with no glide. */
    private static void scroll() throws Exception {
        say("scroll: two fingers up 300 px, rest, lift");
        Touch t = new Touch();
        t.down(500, 600);
        t.pause(20);
        t.down(700, 600);
        for (int i = 0; i < 30; i++) {
            t.pause(16);
            t.moveAll(0, -10);
        }
        t.pause(200);
        t.up(1);
        t.pause(10);
        t.up(0);
        pause(800);
    }

    /** Two fingers flick down 320 px in 80 ms and lift moving: the scroll glides on. */
    private static void flick() throws Exception {
        say("flick: two fingers down 320 px in 80 ms");
        Touch t = new Touch();
        t.down(500, 200);
        t.pause(20);
        t.down(700, 200);
        for (int i = 0; i < 8; i++) {
            t.pause(10);
            t.moveAll(0, 40);
        }
        t.pause(5);
        t.up(1);
        t.pause(5);
        t.up(0);
        pause(4_000); // let the glide finish
    }

    /** Fingers spread apart around a fixed centre: neither scroll nor click. */
    private static void pinch() throws Exception {
        say("pinch: fingers spread around (640, 400), expect nothing");
        Touch t = new Touch();
        t.down(590, 400);
        t.pause(20);
        t.down(690, 400);
        for (int i = 0; i < 10; i++) {
            t.pause(16);
            t.move(0, -10, 0);
            t.move(1, 10, 0);
            t.send(MotionEvent.ACTION_MOVE);
        }
        t.pause(50);
        t.up(1);
        t.pause(10);
        t.up(0);
        pause(800);
    }

    /** Toggles RevDesk's HUD; run it twice to put it back. */
    private static void threeFingerTap() throws Exception {
        say("tap3: three-finger tap (toggles the HUD on the tablet only)");
        Touch t = new Touch();
        t.down(400, 500);
        t.pause(20);
        t.down(520, 500);
        t.pause(20);
        t.down(640, 500);
        t.pause(80);
        t.up(2);
        t.up(1);
        t.up(0);
        pause(800);
    }

    /** Three fingers swipe together in one direction: Mission Control / App Exposé / Spaces. */
    private static void threeFingerSwipe(String label, float stepX, float stepY) throws Exception {
        say("swipe3 " + label + ": three fingers moving (" + stepX + ", " + stepY + ") per frame");
        Touch t = new Touch();
        t.down(500, 400);
        t.pause(15);
        t.down(640, 400);
        t.pause(15);
        t.down(780, 400);
        for (int i = 0; i < 6; i++) {
            t.pause(16);
            t.moveAll(stepX, stepY);
        }
        t.pause(20);
        t.up(2);
        t.up(1);
        t.up(0);
        pause(900);
    }

    /** Fingers on the glass; ids stay with their finger while indexes shift as fingers lift. */
    private static final class Touch {
        private final long downTime = SystemClock.uptimeMillis();
        private final List<Integer> ids = new ArrayList<>();
        private final List<float[]> positions = new ArrayList<>();
        private int nextId;

        void down(float x, float y) throws Exception {
            ids.add(nextId++);
            positions.add(new float[] {x, y});
            int index = ids.size() - 1;
            send(index == 0 ? MotionEvent.ACTION_DOWN : MotionEvent.ACTION_POINTER_DOWN | (index << MotionEvent.ACTION_POINTER_INDEX_SHIFT));
        }

        void move(int index, float dx, float dy) {
            positions.get(index)[0] += dx;
            positions.get(index)[1] += dy;
        }

        void moveAll(float dx, float dy) throws Exception {
            for (int i = 0; i < positions.size(); i++) move(i, dx, dy);
            send(MotionEvent.ACTION_MOVE);
        }

        void up(int index) throws Exception {
            send(ids.size() == 1 ? MotionEvent.ACTION_UP : MotionEvent.ACTION_POINTER_UP | (index << MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            ids.remove(index);
            positions.remove(index);
        }

        void pause(long ms) {
            TouchProbe.pause(ms);
        }

        void send(int action) throws Exception {
            int count = ids.size();
            MotionEvent.PointerProperties[] properties = new MotionEvent.PointerProperties[count];
            MotionEvent.PointerCoords[] coords = new MotionEvent.PointerCoords[count];
            for (int i = 0; i < count; i++) {
                properties[i] = new MotionEvent.PointerProperties();
                properties[i].id = ids.get(i);
                properties[i].toolType = MotionEvent.TOOL_TYPE_FINGER;
                coords[i] = new MotionEvent.PointerCoords();
                coords[i].x = positions.get(i)[0];
                coords[i].y = positions.get(i)[1];
                coords[i].pressure = 1;
                coords[i].size = 0.1f;
            }
            MotionEvent event = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), action, count, properties, coords,
                    0, 0, 1, 1, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, 0);
            inject.invoke(inputManager, event, INJECT_WAIT_FOR_FINISH);
            event.recycle();
        }
    }

    private static void send(InputEvent event) throws Exception {
        inject.invoke(inputManager, event, INJECT_WAIT_FOR_FINISH);
    }

    private static void pause(long ms) {
        SystemClock.sleep(ms);
    }

    private static void say(String message) {
        System.out.println(String.format("[%d] %s", SystemClock.uptimeMillis(), message));
    }

    private TouchProbe() {}
}
