package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;

/** Pure JVM tests for Bluetooth keyboards and mice: key mapping, mouse buttons and wheel, device kinds. */
public final class BluetoothInputTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("Android keys map to macOS virtual key codes", BluetoothInputTest::keyMap);
        run("modifiers, and Ctrl ↔ ⌘ swapped on request", BluetoothInputTest::modifiers);
        run("INPUT_HARDWARE_KEY wire format", BluetoothInputTest::wire);
        run("mouse moves, presses and releases at the pointer", BluetoothInputTest::mouseButtons);
        run("one button at a time, held button lifted on cancel", BluetoothInputTest::mouseOneButton);
        run("wheel notches scroll a fixed step", BluetoothInputTest::wheel);
        run("device kinds from class of device and name", BluetoothInputTest::kinds);
        run("INPUT_MOUSE_REL wire format (same vector as the host)", BluetoothInputTest::mouseRelWire);
        run("raw Linux keys: mapping, modifiers from held keys, Caps Lock, release all", BluetoothInputTest::linuxKeys);
        run("revdesk-inputd lines", BluetoothInputTest::inputdLines);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " Bluetooth input tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void keyMap() {
        assertEq(HardwareKeys.macKeyCode(29, false), 0, "A → kVK_ANSI_A");
        assertEq(HardwareKeys.macKeyCode(31, false), 8, "C → kVK_ANSI_C");
        assertEq(HardwareKeys.macKeyCode(54, false), 6, "Z → kVK_ANSI_Z");
        assertEq(HardwareKeys.macKeyCode(7, false), 29, "0 → kVK_ANSI_0");
        assertEq(HardwareKeys.macKeyCode(12, false), 23, "5 → kVK_ANSI_5");
        assertEq(HardwareKeys.macKeyCode(66, false), 36, "Enter → Return");
        assertEq(HardwareKeys.macKeyCode(67, false), 51, "Backspace → Delete");
        assertEq(HardwareKeys.macKeyCode(112, false), 117, "Forward delete");
        assertEq(HardwareKeys.macKeyCode(21, false), 123, "← arrow");
        assertEq(HardwareKeys.macKeyCode(131, false), 122, "F1");
        assertEq(HardwareKeys.macKeyCode(142, false), 111, "F12");
        assertEq(HardwareKeys.macKeyCode(117, false), 55, "Windows/⌘ key → Command");
        assertEq(HardwareKeys.macKeyCode(113, false), 59, "Ctrl → Control");
        assertEq(HardwareKeys.macKeyCode(113, true), 55, "swapped: Ctrl → Command");
        assertEq(HardwareKeys.macKeyCode(118, true), 62, "swapped: right ⌘ → right Control");
        assertEq(HardwareKeys.macKeyCode(153, false), 92, "keypad 9");
        assertEq(HardwareKeys.macKeyCode(24, false), -1, "volume stays on the tablet");
        assertEq(HardwareKeys.macKeyCode(4, false), -1, "Back stays on the tablet");
        assertEq(HardwareKeys.macKeyCode(-3, false), -1, "nonsense");
        assertEq(HardwareKeys.macKeyCode(9999, false), -1, "past the table");
    }

    static void modifiers() {
        int shiftCtrl = HardwareKeys.META_SHIFT_ON | HardwareKeys.META_CTRL_ON;
        assertEq(HardwareKeys.modifiers(shiftCtrl, false), HardwareKeys.MOD_SHIFT | HardwareKeys.MOD_CONTROL, "⇧⌃");
        assertEq(HardwareKeys.modifiers(shiftCtrl, true), HardwareKeys.MOD_SHIFT | HardwareKeys.MOD_COMMAND, "⇧⌃ swapped → ⇧⌘");
        assertEq(HardwareKeys.modifiers(HardwareKeys.META_META_ON, false), HardwareKeys.MOD_COMMAND, "⌘");
        assertEq(HardwareKeys.modifiers(HardwareKeys.META_ALT_ON | HardwareKeys.META_CAPS_LOCK_ON, false),
                HardwareKeys.MOD_OPTION | HardwareKeys.MOD_CAPS_LOCK, "⌥⇪");
        assertEq(HardwareKeys.modifiers(0, true), 0, "none");
    }

    static void wire() {
        byte[] p = Protocol.encodeInputHardwareKey(true, true, 8, HardwareKeys.MOD_COMMAND | HardwareKeys.MOD_SHIFT);
        assertEq(hex(p), "03000809", "⌘⇧C held, repeating (same vector as the host test)");
        assertEq(hex(Protocol.encodeInputHardwareKey(false, false, 123, 0)), "00007b00", "← released");
        assertEq(Protocol.MSG_INPUT_HARDWARE_KEY, 0x1C, "message type");
        assertEq(Protocol.CAP_HARDWARE_KEYBOARD, 0x20, "capability bit");
        assertEq(Protocol.FEATURE_HARDWARE_KEYBOARD, 0x02, "feature bit");
        boolean threw = false;
        try {
            Protocol.encodeInputHardwareKey(true, false, 128, 0);
        } catch (IllegalArgumentException e) {
            threw = true;
        }
        assertTrue(threw, "key code past the Mac's range is refused");
    }

    static void mouseButtons() {
        Recorder r = new Recorder();
        MouseInput mouse = new MouseInput(r);
        mouse.onSample(100, 200, 0);
        mouse.onSample(100, 200, 0);  // same spot: nothing new
        mouse.onSample(110, 200, MouseInput.BUTTON_PRIMARY);
        mouse.onSample(150, 220, MouseInput.BUTTON_PRIMARY);
        mouse.onSample(150, 220, 0);
        mouse.onSample(150, 220, MouseInput.BUTTON_SECONDARY);
        mouse.onSample(150, 220, 0);
        assertEq(r.log(), "move L 100,200|move L 110,200|down L 110,200|move L 150,220|up L 150,220"
                + "|down R 150,220|up R 150,220", "move, left drag, right click");
    }

    static void mouseOneButton() {
        Recorder r = new Recorder();
        MouseInput mouse = new MouseInput(r);
        mouse.onSample(5, 5, MouseInput.BUTTON_PRIMARY);
        mouse.onSample(5, 5, MouseInput.BUTTON_PRIMARY | MouseInput.BUTTON_SECONDARY);
        mouse.onSample(5, 5, MouseInput.BUTTON_SECONDARY);  // left lifts, right still down: right presses now
        assertTrue(mouse.isPressed(), "right held");
        mouse.cancel();
        assertTrue(!mouse.isPressed(), "nothing held after cancel");
        assertEq(r.log(), "move L 5,5|down L 5,5|up L 5,5|down R 5,5|up R 5,5", "second button waits");
    }

    static void wheel() {
        Recorder r = new Recorder();
        MouseInput mouse = new MouseInput(r);
        mouse.onWheel(300, 400, 1f, 0f);
        mouse.onWheel(300, 400, 0f, 0f);  // nothing
        mouse.onWheel(300, 400, -2f, 1f);
        int step = MouseInput.WHEEL_STEP;
        assertEq(r.log(), "scroll 1 0," + step + "|scroll 3 0,0|scroll 1 " + (-step) + "," + (-2 * step) + "|scroll 3 0,0",
                "wheel away scrolls content down, right tilt moves it left");
        Recorder big = new Recorder();
        new MouseInput(big).onWheel(0, 0, 100f, 0f);
        assertEq(big.log(), "scroll 1 0," + Short.MAX_VALUE + "|scroll 3 0,0", "huge notch clamps to int16");
    }

    static void kinds() {
        assertEq(BluetoothKinds.kind(0x0540, "K380"), BluetoothKinds.KIND_KEYBOARD, "peripheral keyboard");
        assertEq(BluetoothKinds.kind(0x0580, null), BluetoothKinds.KIND_MOUSE, "peripheral pointing");
        assertEq(BluetoothKinds.kind(0x25C0, "Combo"), BluetoothKinds.KIND_KEYBOARD_MOUSE, "keyboard + pointing (service bits set)");
        assertEq(BluetoothKinds.kind(0x0508, "Pad"), BluetoothKinds.KIND_OTHER_INPUT, "gamepad");
        assertEq(BluetoothKinds.kind(0x020C, "Phone"), BluetoothKinds.KIND_NOT_INPUT, "smartphone");
        assertEq(BluetoothKinds.kind(0x1F00, "MX Master 3"), BluetoothKinds.KIND_UNKNOWN, "LE, no hint");
        assertEq(BluetoothKinds.kind(0x1F00, "BT Mouse M336"), BluetoothKinds.KIND_MOUSE, "LE mouse by name");
        assertEq(BluetoothKinds.kind(-1, "Magic Keyboard"), BluetoothKinds.KIND_KEYBOARD, "no class, keyboard by name");
        assertTrue(BluetoothKinds.worthListing(BluetoothKinds.KIND_UNKNOWN, true), "named unknown listed");
        assertTrue(!BluetoothKinds.worthListing(BluetoothKinds.KIND_UNKNOWN, false), "nameless beacon hidden");
        assertTrue(!BluetoothKinds.worthListing(BluetoothKinds.KIND_NOT_INPUT, true), "headphones hidden");
        assertTrue(BluetoothKinds.sortRank(BluetoothKinds.KIND_MOUSE) < BluetoothKinds.sortRank(BluetoothKinds.KIND_UNKNOWN),
                "mice before unknown");
    }

    static void mouseRelWire() {
        int buttons = Protocol.MOUSE_LEFT | Protocol.MOUSE_MIDDLE;
        assertEq(hex(Protocol.encodeInputMouseRel(-3, 300, buttons, -1, 2)), "fffd012c05ff02", "vector");
        assertEq(hex(Protocol.encodeInputMouseRel(99999, -99999, 0, 500, -500)), "7fff8000007f80", "clamped");
        assertEq(Protocol.MSG_INPUT_MOUSE_REL, 0x1D, "type");
        assertEq(Protocol.CAP_MOUSE_REL, 0x40, "capability");
        assertEq(Protocol.FEATURE_MOUSE_REL, 0x04, "feature");
    }

    static void linuxKeys() {
        assertEq(LinuxKeyboard.macKeyCode(30, false), 0, "KEY_A");
        assertEq(LinuxKeyboard.macKeyCode(46, false), 8, "KEY_C");
        assertEq(LinuxKeyboard.macKeyCode(2, false), 18, "KEY_1");
        assertEq(LinuxKeyboard.macKeyCode(11, false), 29, "KEY_0");
        assertEq(LinuxKeyboard.macKeyCode(28, false), 36, "Enter");
        assertEq(LinuxKeyboard.macKeyCode(105, false), 123, "←");
        assertEq(LinuxKeyboard.macKeyCode(88, false), 111, "F12");
        assertEq(LinuxKeyboard.macKeyCode(125, false), 55, "Meta → ⌘");
        assertEq(LinuxKeyboard.macKeyCode(29, true), 55, "swapped Ctrl → ⌘");
        assertEq(LinuxKeyboard.macKeyCode(115, false), -1, "volume up has no Mac key");
        LinuxKeyboard k = new LinuxKeyboard();
        assertEq(String.valueOf(k.onKey(125, 1, false)), "down 55 mods " + HardwareKeys.MOD_COMMAND, "⌘ down");
        assertEq(String.valueOf(k.onKey(46, 1, false)), "down 8 mods " + HardwareKeys.MOD_COMMAND, "⌘C");
        assertEq(String.valueOf(k.onKey(46, 2, false)), "repeat 8 mods " + HardwareKeys.MOD_COMMAND, "repeat");
        assertEq(String.valueOf(k.onKey(46, 0, false)), "up 8 mods " + HardwareKeys.MOD_COMMAND, "C up");
        assertEq(String.valueOf(k.onKey(125, 0, false)), "up 55 mods 0", "⌘ up");
        assertTrue(k.onKey(58, 1, false) == null, "Caps Lock is not sent");
        k.onKey(58, 0, false);
        assertEq(String.valueOf(k.onKey(30, 1, false)), "down 0 mods " + HardwareKeys.MOD_CAPS_LOCK, "caps rides along");
        k.onKey(42, 1, false);
        LinuxKeyboard.Press[] rel = k.releaseAll();
        assertEq(rel.length, 2, "A and Shift still held");
        assertEq(k.modifiers(), HardwareKeys.MOD_CAPS_LOCK, "nothing held after release");
        assertTrue(k.onKey(115, 1, false) == null, "volume ignored");
    }

    static void inputdLines() {
        InputdLines.Parsed p = new InputdLines.Parsed();
        assertEq(InputdLines.parse("M 4 -2 3 -1 0", p), InputdLines.MOUSE, "mouse");
        assertEq(p.ints[0] + "," + p.ints[1] + "," + p.ints[2] + "," + p.ints[3] + "," + p.ints[4], "4,-2,3,-1,0", "mouse values");
        assertEq(InputdLines.parse("K 30 1", p), InputdLines.KEY, "key");
        assertEq(p.ints[0] + "," + p.ints[1], "30,1", "key values");
        assertEq(InputdLines.parse("DEVS 2", p), InputdLines.DEVICE_COUNT, "count");
        assertEq(p.ints[0], 2, "count value");
        assertEq(InputdLines.parse("DEV mouse 1 BT5.1 Mouse", p), InputdLines.DEVICE, "device");
        assertEq(p.ints[0] + "," + p.ints[1] + "," + p.text, "1,1,BT5.1 Mouse", "device values, name with spaces");
        assertEq(InputdLines.parse("DEV both 0 K400", p), InputdLines.DEVICE, "combo");
        assertEq(p.ints[0], 3, "both kinds");
        assertEq(InputdLines.parse("M 1 2", p), InputdLines.NONE, "short mouse");
        assertEq(InputdLines.parse("M 1 x 0 0 0", p), InputdLines.NONE, "garbage");
        assertEq(InputdLines.parse("DEV toaster 0 X", p), InputdLines.NONE, "unknown kind");
        assertEq(InputdLines.parse("", p), InputdLines.NONE, "empty");
    }

    private static final class Recorder implements MouseInput.Sink {
        final List<String> events = new ArrayList<>();

        @Override
        public void pointer(int action, int button, int x, int y) {
            String name = action == Protocol.POINTER_MOVE ? "move" : action == Protocol.POINTER_DOWN ? "down" : "up";
            events.add(name + " " + (button == Protocol.BUTTON_LEFT ? "L" : "R") + " " + x + "," + y);
        }

        @Override
        public void scroll(int phase, int dx, int dy, int x, int y) {
            events.add("scroll " + phase + " " + dx + "," + dy);
        }

        String log() {
            return String.join("|", events);
        }
    }

    private static String hex(byte[] b) {
        StringBuilder sb = new StringBuilder();
        for (byte x : b) sb.append(String.format("%02x", x & 0xFF));
        return sb.toString();
    }

    private interface Body {
        void run();
    }

    private static void run(String name, Body body) {
        int before = failures.size();
        try {
            body.run();
        } catch (RuntimeException e) {
            failures.add(name + ": " + e);
        }
        if (failures.size() == before) {
            passed++;
            System.out.println("ok   " + name);
        } else {
            System.out.println("FAIL " + name);
        }
    }

    private static void assertEq(Object actual, Object expected, String what) {
        if (!expected.equals(actual)) failures.add(what + ": expected " + expected + ", got " + actual);
    }

    private static void assertTrue(boolean ok, String what) {
        if (!ok) failures.add(what);
    }
}
