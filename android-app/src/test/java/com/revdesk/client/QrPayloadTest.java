package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;

/** Pure JVM tests for QrPayload URI encoding/decoding parity with mac-host QrPayload.swift. */
public final class QrPayloadTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    /** Same URI shape as mac-host QrPayload.encodeURI for several routes. */
    static void multiRoute() {
        String uri = "revdesk://connect?mode=usb&host=127.0.0.1&port=47910&secret=kunci-panjang-123"
                + "&r=usb,127.0.0.1,47910&r=lan,192.168.1.42,47910&r=remote,10.213.157.167,47910"
                + "&r=wss,wss%3A%2F%2Fabc-def.trycloudflare.com%2F,443&r=bogus,x,1";
        QrPayload p = QrPayload.decodeURI(uri);
        if (p == null) throw new AssertionError("multi-route URI parsed");
        if (p.routes.size() != 4) throw new AssertionError("4 valid routes, got " + p.routes.size());
        String[] modes = {"usb", "lan", "remote", "wss"};
        for (int i = 0; i < 4; i++) {
            if (!modes[i].equals(p.routes.get(i).mode)) throw new AssertionError("route order " + i);
        }
        if (!p.routes.get(3).endpoint.useWebSocket || p.routes.get(3).port != 443) throw new AssertionError("wss route");
        if (!p.routes.get(2).remoteMode) throw new AssertionError("vpn route is remote");
        if (!"usb".equals(p.mode)) throw new AssertionError("primary is first route");
        // A 6-digit PIN drops the WSS route but keeps the others.
        QrPayload pin = QrPayload.decodeURI("revdesk://connect?mode=lan&host=192.168.1.42&port=47910&secret=123456"
                + "&r=lan,192.168.1.42,47910&r=wss,wss%3A%2F%2Fabc.trycloudflare.com,443");
        if (pin == null || pin.routes.size() != 1 || !"lan".equals(pin.mode)) throw new AssertionError("pin drops wss");
        // Old single-route URI still works and lists itself as its only route.
        QrPayload legacy = QrPayload.decodeURI("revdesk://connect?mode=lan&host=192.168.1.42&port=47910&secret=123456");
        if (legacy == null || legacy.routes.size() != 1 || legacy.routes.get(0) != legacy) throw new AssertionError("legacy");
    }

    public static void main(String[] args) {
        run("decodes LAN, VPN remote, WSS, and USB URIs including reserved passphrase chars", QrPayloadTest::decodeAllModes);
        run("rejects invalid schemes, missing fields, weak WSS secrets, non-loopback ws/usb", QrPayloadTest::rejectInvalid);
        run("all-in-one QR: every route in order, invalid ones dropped, legacy fallback", QrPayloadTest::multiRoute);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " qr payload tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void decodeAllModes() {
        QrPayload lan = QrPayload.decodeURI("revdesk://connect?mode=lan&host=192.168.88.117&port=47910&secret=123456");
        check(lan != null, "lan parsed");
        assertEq(lan.mode, QrPayload.MODE_LAN, "lan mode");
        assertEq(lan.host, "192.168.88.117", "lan host");
        assertEq(lan.port, 47910, "lan port");
        assertEq(lan.secret, "123456", "lan secret");
        check(!lan.remoteMode, "lan remoteMode false");

        QrPayload vpn = QrPayload.decodeURI(
                "revdesk://connect?mode=remote&host=%5Bfd00%3A%3A1%5D&port=47910&secret=pass%2Bwith%26chars%3D2026%21");
        check(vpn != null, "vpn parsed");
        assertEq(vpn.mode, QrPayload.MODE_REMOTE, "vpn mode");
        assertEq(vpn.host, "fd00::1", "vpn ipv6 normalized");
        assertEq(vpn.secret, "pass+with&chars=2026!", "vpn secret decoded");
        check(vpn.remoteMode, "vpn remoteMode true");

        QrPayload wss = QrPayload.decodeURI(
                "revdesk://connect?mode=wss&host=wss%3A%2F%2Fquiet-river-42.trycloudflare.com%2F&port=443&secret=CB4eMirwhKU2Kpmx");
        check(wss != null, "wss parsed");
        assertEq(wss.mode, QrPayload.MODE_WSS, "wss mode");
        assertEq(wss.endpoint.displayHost(), "wss://quiet-river-42.trycloudflare.com", "wss endpoint");
        assertEq(wss.port, 443, "wss port");
        assertEq(wss.secret, "CB4eMirwhKU2Kpmx", "wss secret");
        check(wss.remoteMode && wss.endpoint.useWebSocket, "wss flags");

        QrPayload usb = QrPayload.decodeURI("revdesk://connect?mode=usb&host=127.0.0.1&port=47910&secret=123456");
        check(usb != null, "usb parsed");
        assertEq(usb.mode, QrPayload.MODE_USB, "usb mode");
        assertEq(usb.host, "127.0.0.1", "usb host");
        assertEq(usb.port, 47910, "usb port");
        assertEq(usb.secret, "123456", "usb secret");
        check(!usb.remoteMode && !usb.endpoint.useWebSocket, "usb flags");
    }

    static void rejectInvalid() {
        check(QrPayload.decodeURI("https://example.com?mode=lan&host=1.2.3.4&port=47910&secret=123456") == null, "bad scheme");
        check(QrPayload.decodeURI("revdesk://connect?mode=usb&host=192.168.1.7&port=47910&secret=123456") == null, "usb non-loopback");
        check(QrPayload.decodeURI("revdesk://connect?mode=wss&host=wss%3A%2F%2Ffoo.trycloudflare.com&port=443&secret=123456") == null, "weak wss pin");
        check(QrPayload.decodeURI("revdesk://connect?mode=wss&host=ws%3A%2F%2Fexample.com&port=80&secret=CB4eMirwhKU2Kpmx") == null, "plain ws");
        check(QrPayload.decodeURI("revdesk://connect?mode=lan&host=192.168.1.7&port=47910") == null, "missing secret");
        check(QrPayload.decodeURI("revdesk://connect?mode=lan&host=192.168.1.7&port=99999&secret=123456") == null, "bad port");
        check(QrPayload.decodeURI("revdesk://connect?mode=lan&host=192.168.1.7&port=47910&secret=%GG123456") == null, "bad percent escape");
        check(QrPayload.decodeURI(null) == null, "null input");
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

    private QrPayloadTest() {}
}
