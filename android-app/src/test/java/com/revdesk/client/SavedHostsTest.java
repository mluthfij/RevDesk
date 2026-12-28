package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;

/**
 * Tests SavedHostsStore's pure serialization and upsert/dedup/limit logic (no SharedPreferences).
 */
public final class SavedHostsTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("round-trip preserves entries with IPv6 normalization and safe escaping", SavedHostsTest::roundTrip);
        run("upsert deduplicates by host and port and moves latest to top", SavedHostsTest::upsertAndCap);
        run("remove deletes exact host and port only", SavedHostsTest::removeEntry);
        run("corrupt lines are skipped cleanly", SavedHostsTest::corruptInput);
        run("round-trip preserves wss tunnel URLs cleanly", SavedHostsTest::wssRoundTrip);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " saved host tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void roundTrip() {
        List<SavedHostsStore.Entry> list = new ArrayList<>();
        list.add(new SavedHostsStore.Entry("Mac\tRumah\n1", "[fd00::1]", 47910, true));
        list.add(new SavedHostsStore.Entry("Kantor", "192.168.10.7", 48000, false));
        String serialized = SavedHostsStore.serialize(list);
        check(!serialized.contains("\t") || serialized.split("\n").length == 2, "one record per line");
        List<SavedHostsStore.Entry> parsed = SavedHostsStore.deserialize(serialized);
        assertEq(parsed.size(), 2, "size");
        assertEq(parsed.get(0).label, "Mac Rumah 1", "control chars sanitized");
        assertEq(parsed.get(0).host, "fd00::1", "IPv6 brackets stripped");
        assertEq(parsed.get(0).port, 47910, "port");
        check(parsed.get(0).remotePreset, "remotePreset preserved");
        assertEq(parsed.get(1).label, "Kantor", "second label");
        check(!parsed.get(1).remotePreset, "LAN preset preserved");
    }

    static void upsertAndCap() {
        List<SavedHostsStore.Entry> list = new ArrayList<>();
        for (int i = 1; i <= 12; i++) {
            list = SavedHostsStore.upsert(list, new SavedHostsStore.Entry("Host " + i, "10.0.0." + i, 47910, true));
        }
        assertEq(list.size(), SavedHostsStore.MAX_ENTRIES, "capped at 10 entries");
        assertEq(list.get(0).host, "10.0.0.12", "newest first");
        assertEq(list.get(9).host, "10.0.0.3", "oldest evicted");

        list = SavedHostsStore.upsert(list, new SavedHostsStore.Entry("Renamed", "10.0.0.5", 47910, false));
        assertEq(list.size(), SavedHostsStore.MAX_ENTRIES, "dedup does not grow list");
        assertEq(list.get(0).host, "10.0.0.5", "updated entry moved to top");
        assertEq(list.get(0).label, "Renamed", "label updated");
        check(!list.get(0).remotePreset, "preset updated");
    }

    static void removeEntry() {
        List<SavedHostsStore.Entry> list = new ArrayList<>();
        list = SavedHostsStore.upsert(list, new SavedHostsStore.Entry("A", "10.0.0.1", 47910, false));
        list = SavedHostsStore.upsert(list, new SavedHostsStore.Entry("B", "10.0.0.1", 47911, true));
        list = SavedHostsStore.remove(list, "10.0.0.1", 47910);
        assertEq(list.size(), 1, "one removed");
        assertEq(list.get(0).port, 47911, "other port kept");
    }

    static void corruptInput() {
        List<SavedHostsStore.Entry> parsed = SavedHostsStore.deserialize("badline\n\n1|2|notaport|0\nLabel\t10.147.0.5\t47910\t1\n");
        assertEq(parsed.size(), 1, "only valid line parsed");
        assertEq(parsed.get(0).host, "10.147.0.5", "valid host");
    }

    static void wssRoundTrip() {
        List<SavedHostsStore.Entry> list = new ArrayList<>();
        list.add(new SavedHostsStore.Entry("Starbucks", "wss://revdesk.example.com", 443, true));
        String serialized = SavedHostsStore.serialize(list);
        List<SavedHostsStore.Entry> parsed = SavedHostsStore.deserialize(serialized);
        assertEq(parsed.size(), 1, "one wss entry");
        assertEq(parsed.get(0).host, "wss://revdesk.example.com", "wss preserved");
        assertEq(parsed.get(0).port, 443, "port 443");
        check(parsed.get(0).remotePreset, "remotePreset true");
        assertEq(parsed.get(0).displayText(), "Starbucks\nwss://revdesk.example.com · Remote", "no ipv6 brackets around wss");
    }

    interface TestBody { void run(); }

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

    static void check(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    static void assertEq(Object actual, Object expected, String message) {
        if (actual == null ? expected != null : !actual.equals(expected)) {
            throw new AssertionError(message + ": expected <" + expected + "> but was <" + actual + ">");
        }
    }

    private SavedHostsTest() {}
}
