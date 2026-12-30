package com.revdesk.client;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;

/**
 * Pure JVM tests for HostDirectory (auto-connect migration, local host aliases, status labels).
 */
public final class HostDirectoryTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();
    private static final String ID_A = "00112233445566778899aabbccddeeff";
    private static final String ID_B = "ffeeddccbbaa99887766554433221100";

    public static void main(String[] args) {
        run("auto-connect defaults off and migrates legacy true once", HostDirectoryTest::autoConnectPolicy);
        run("aliases round-trip Unicode, control chars, and case-insensitive IDs", HostDirectoryTest::aliasRoundTrip);
        run("blank alias clears custom name and falls back to host name", HostDirectoryTest::aliasClearAndFallback);
        run("corrupt alias lines are ignored safely", HostDirectoryTest::aliasCorruptInput);
        run("long alias truncates cleanly without splitting surrogate pair", HostDirectoryTest::aliasTruncation);
        run("status labels reflect real discovery and transport state", HostDirectoryTest::statusLabels);
        run("endpoint summary formats USB, LAN, IPv6, and WSS cleanly", HostDirectoryTest::endpointSummary);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " host directory tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void autoConnectPolicy() {
        check(!HostDirectory.shouldAutoConnect(false, true), "legacy true must migrate to off");
        check(!HostDirectory.shouldAutoConnect(false, false), "fresh install defaults off");
        check(!HostDirectory.shouldAutoConnect(true, false), "migrated off stays off");
        check(HostDirectory.shouldAutoConnect(true, true), "explicit opt-in after migration is honored");
    }

    static void aliasRoundTrip() {
        Map<String, String> aliases = Collections.emptyMap();
        aliases = HostDirectory.withAlias(aliases, ID_A.toUpperCase(java.util.Locale.US), "  Studio\tMac\nMeja  ");
        aliases = HostDirectory.withAlias(aliases, ID_B, "Windows Kantor 🚀");
        String encoded = HostDirectory.serializeAliases(aliases);
        Map<String, String> parsed = HostDirectory.parseAliases(encoded);
        assertEq(parsed.size(), 2, "two aliases");
        assertEq(HostDirectory.resolveDisplayName(ID_A, "MacBook", parsed), "Studio Mac Meja", "alias overrides host name");
        assertEq(HostDirectory.resolveDisplayName(ID_B.toUpperCase(java.util.Locale.US), "PC", parsed),
                "Windows Kantor 🚀", "unicode alias preserved");
    }

    static void aliasClearAndFallback() {
        Map<String, String> aliases = HostDirectory.withAlias(null, ID_A, "Alias Lama");
        aliases = HostDirectory.withAlias(aliases, ID_A, "   \t  ");
        assertEq(aliases.size(), 0, "blank alias removes override");
        assertEq(HostDirectory.resolveDisplayName(ID_A, "MacBook Pro", aliases), "MacBook Pro", "fallback used");

        aliases = HostDirectory.withAlias(aliases, ID_A, "Alias Dua");
        aliases = HostDirectory.withoutAlias(aliases, ID_A.toUpperCase(java.util.Locale.US));
        assertEq(HostDirectory.resolveDisplayName(ID_A, "", aliases), "Host", "empty fallback");
    }

    static void aliasCorruptInput() {
        String raw = "badline\nnothex\t4142\n" + ID_A + "\tzzz\n" + ID_A + "\t4b616e746f72\n" + "1234\t4142\n";
        Map<String, String> parsed = HostDirectory.parseAliases(raw);
        assertEq(parsed.size(), 1, "only valid alias line kept");
        assertEq(HostDirectory.resolveDisplayName(ID_A, "Mac", parsed), "Kantor", "valid decoded alias");
    }

    static void aliasTruncation() {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < 47; i++) sb.append('a');
        sb.append("🚀z");
        String normalized = HostDirectory.normalizeAlias(sb.toString());
        assertEq(normalized.length(), 47, "high surrogate not left dangling");
    }

    static void statusLabels() {
        assertEq(HostDirectory.statusOf(true, false, "LAN"), HostDirectory.STATUS_CONNECTED, "connected wins");
        assertEq(HostDirectory.statusOf(false, true, "LAN"), HostDirectory.STATUS_ONLINE, "discovered LAN online");
        assertEq(HostDirectory.statusOf(false, false, "LAN"), HostDirectory.STATUS_OFFLINE, "missing LAN offline");
        assertEq(HostDirectory.statusOf(false, false, ""), HostDirectory.STATUS_OFFLINE, "unknown kind offline");
        assertEq(HostDirectory.statusOf(false, false, "VPN"), HostDirectory.STATUS_READY, "VPN not falsely offline");
        assertEq(HostDirectory.statusOf(false, false, "WSS"), HostDirectory.STATUS_READY, "WSS not falsely offline");
        assertEq(HostDirectory.statusOf(false, false, "USB"), HostDirectory.STATUS_READY, "USB not falsely offline");
        assertEq(HostDirectory.statusLabel(HostDirectory.STATUS_CONNECTED), "Connected", "label connected");
        assertEq(HostDirectory.statusLabel(HostDirectory.STATUS_ONLINE), "Online", "label online");
        assertEq(HostDirectory.statusLabel(HostDirectory.STATUS_READY), "Saved", "label saved");
        assertEq(HostDirectory.statusLabel(HostDirectory.STATUS_OFFLINE), "Offline", "label offline");
    }

    static void endpointSummary() {
        assertEq(HostDirectory.endpointSummary("127.0.0.1", 47910, "USB"), "USB cable · :47910", "USB summary");
        assertEq(HostDirectory.endpointSummary("192.168.1.5", 47910, "LAN"), "LAN · 192.168.1.5:47910", "LAN summary");
        assertEq(HostDirectory.endpointSummary("fd00::1", 47910, "VPN"), "VPN · [fd00::1]:47910", "IPv6 summary");
        assertEq(HostDirectory.endpointSummary("wss://rev.example.com", 443, "WSS"), "WSS · wss://rev.example.com", "WSS summary");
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

    private HostDirectoryTest() {}
}
