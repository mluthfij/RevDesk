package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;

/** Pure JVM tests for MacKeyRow: sticky Mac modifiers and the key presses they make. */
public final class MacKeyRowTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("a key alone is one down and one up", MacKeyRowTest::plainKey);
        run("⌘C presses Command around C, like a Mac keyboard", MacKeyRowTest::commandC);
        run("modifiers go down in order and up in reverse", MacKeyRowTest::severalModifiers);
        run("ONCE is used up by one key, LOCKED stays until tapped again", MacKeyRowTest::stickyStates);
        run("characters map to the ABC layout, capitals and symbols with Shift", MacKeyRowTest::characters);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " Mac key row tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void plainKey() {
        MacKeyRow row = new MacKeyRow();
        assertEquals(row.tap(MacKeyRow.KEY_ESCAPE, 0).toString(), "[down 53/0, up 53/0]", "escape");
    }

    static void commandC() {
        MacKeyRow row = new MacKeyRow();
        int cmd = HardwareKeys.MOD_COMMAND;
        assertEquals(row.tap(MacKeyRow.KEY_C, cmd).toString(),
                "[down 55/" + cmd + ", down 8/" + cmd + ", up 8/" + cmd + ", up 55/0]", "shortcut button ⌘C");
        row.tapModifier(MacKeyRow.COMMAND);
        assertEquals(row.tap(MacKeyRow.KEY_C, 0).toString(),
                "[down 55/" + cmd + ", down 8/" + cmd + ", up 8/" + cmd + ", up 55/0]", "⌘ tapped, then c");
    }

    static void severalModifiers() {
        MacKeyRow row = new MacKeyRow();
        row.tapModifier(MacKeyRow.COMMAND);
        row.tapModifier(MacKeyRow.SHIFT);
        int shift = HardwareKeys.MOD_SHIFT;
        int both = shift | HardwareKeys.MOD_COMMAND;
        // ⌘⇧Z (redo): Shift first, then Command; released the other way round.
        assertEquals(row.tap(MacKeyRow.KEY_Z, 0).toString(),
                "[down 56/" + shift + ", down 55/" + both + ", down 6/" + both + ", up 6/" + both
                        + ", up 55/" + shift + ", up 56/0]", "⌘⇧Z");
    }

    static void stickyStates() {
        MacKeyRow row = new MacKeyRow();
        assertEquals(row.tapModifier(MacKeyRow.OPTION), MacKeyRow.ONCE, "first tap");
        row.tap(MacKeyRow.KEY_LEFT, 0);
        assertEquals(row.state(MacKeyRow.OPTION), MacKeyRow.OFF, "ONCE used up");
        row.tapModifier(MacKeyRow.SHIFT);
        assertEquals(row.tapModifier(MacKeyRow.SHIFT), MacKeyRow.LOCKED, "second tap locks");
        row.tap(MacKeyRow.KEY_RIGHT, 0);
        row.tap(MacKeyRow.KEY_RIGHT, 0);
        assertEquals(row.armedBits(), HardwareKeys.MOD_SHIFT, "LOCKED stays for several keys");
        assertEquals(row.tapModifier(MacKeyRow.SHIFT), MacKeyRow.OFF, "third tap turns it off");
        row.tapModifier(MacKeyRow.CONTROL);
        row.clear();
        assertEquals(row.anyArmed(), false, "clear turns everything off");
    }

    static void characters() {
        assertEquals(MacKeyRow.keyForChar('c'), MacKeyRow.KEY_C, "c");
        assertEquals(MacKeyRow.keyForChar('Z'), MacKeyRow.KEY_Z | MacKeyRow.NEEDS_SHIFT, "Z");
        assertEquals(MacKeyRow.keyForChar('1'), 18, "1");
        assertEquals(MacKeyRow.keyForChar('!'), 18 | MacKeyRow.NEEDS_SHIFT, "!");
        assertEquals(MacKeyRow.keyForChar(' '), 49, "space");
        assertEquals(MacKeyRow.keyForChar('\n'), MacKeyRow.KEY_RETURN, "newline");
        assertEquals(MacKeyRow.keyForChar('/'), 44, "slash");
        assertEquals(MacKeyRow.keyForChar('?'), 44 | MacKeyRow.NEEDS_SHIFT, "question mark");
        assertEquals(MacKeyRow.keyForChar('é'), -1, "not on the ABC layout");
        // Letters agree with the physical keyboard's table.
        for (char c = 'a'; c <= 'z'; c++) {
            assertEquals(MacKeyRow.keyForChar(c), HardwareKeys.macKeyCode(29 + (c - 'a'), false), "letter " + c);
        }
    }

    private static void run(String name, Runnable test) {
        int before = failures.size();
        test.run();
        if (failures.size() == before) {
            passed++;
            System.out.println("ok   " + name);
        } else {
            System.out.println("FAIL " + name);
        }
    }

    private static void assertEquals(Object actual, Object expected, String what) {
        if (!expected.equals(actual)) failures.add(what + ": expected " + expected + ", got " + actual);
    }
}
