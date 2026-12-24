package com.tabmon.client;

import java.util.ArrayList;
import java.util.List;

/** Pure JVM tests for QrPayload URI encoding/decoding parity with mac-host QrPayload.swift. */
public final class QrPayloadTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("decodes LAN, VPN remote, WSS, and USB URIs including reserved passphrase chars", QrPayloadTest::decodeAllModes);
        run("rejects invalid schemes, missing fields, weak WSS secrets, non-loopback ws/usb", QrPayloadTest::rejectInvalid);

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
        QrPayload lan = QrPayload.decodeURI("tabmon://connect?mode=lan&host=192.168.88.117&port=47910&secret=123456");
        check(lan != null, "lan parsed");
        assertEq(lan.mode, QrPayload.MODE_LAN, "lan mode");
        assertEq(lan.host, "192.168.88.117", "lan host");
        assertEq(lan.port, 47910, "lan port");
        assertEq(lan.secret, "123456", "lan secret");
        check(!lan.remoteMode, "lan remoteMode false");

        QrPayload vpn = QrPayload.decodeURI(
                "tabmon://connect?mode=remote&host=%5Bfd00%3A%3A1%5D&port=47910&secret=pass%2Bwith%26chars%3D2026%21");
        check(vpn != null, "vpn parsed");
        assertEq(vpn.mode, QrPayload.MODE_REMOTE, "vpn mode");
        assertEq(vpn.host, "fd00::1", "vpn ipv6 normalized");
        assertEq(vpn.secret, "pass+with&chars=2026!", "vpn secret decoded");
        check(vpn.remoteMode, "vpn remoteMode true");

        QrPayload wss = QrPayload.decodeURI(
                "tabmon://connect?mode=wss&host=wss%3A%2F%2Fquiet-river-42.trycloudflare.com%2F&port=443&secret=CB4eMirwhKU2Kpmx");
        check(wss != null, "wss parsed");
        assertEq(wss.mode, QrPayload.MODE_WSS, "wss mode");
        assertEq(wss.endpoint.displayHost(), "wss://quiet-river-42.trycloudflare.com", "wss endpoint");
        assertEq(wss.port, 443, "wss port");
        assertEq(wss.secret, "CB4eMirwhKU2Kpmx", "wss secret");
        check(wss.remoteMode && wss.endpoint.useWebSocket, "wss flags");

        QrPayload usb = QrPayload.decodeURI("tabmon://connect?mode=usb&host=127.0.0.1&port=47910&secret=123456");
        check(usb != null, "usb parsed");
        assertEq(usb.mode, QrPayload.MODE_USB, "usb mode");
        assertEq(usb.host, "127.0.0.1", "usb host");
        assertEq(usb.port, 47910, "usb port");
        assertEq(usb.secret, "123456", "usb secret");
        check(!usb.remoteMode && !usb.endpoint.useWebSocket, "usb flags");
    }

    static void rejectInvalid() {
        check(QrPayload.decodeURI("https://example.com?mode=lan&host=1.2.3.4&port=47910&secret=123456") == null, "bad scheme");
        check(QrPayload.decodeURI("tabmon://connect?mode=usb&host=192.168.1.7&port=47910&secret=123456") == null, "usb non-loopback");
        check(QrPayload.decodeURI("tabmon://connect?mode=wss&host=wss%3A%2F%2Ffoo.trycloudflare.com&port=443&secret=123456") == null, "weak wss pin");
        check(QrPayload.decodeURI("tabmon://connect?mode=wss&host=ws%3A%2F%2Fexample.com&port=80&secret=CB4eMirwhKU2Kpmx") == null, "plain ws");
        check(QrPayload.decodeURI("tabmon://connect?mode=lan&host=192.168.1.7&port=47910") == null, "missing secret");
        check(QrPayload.decodeURI("tabmon://connect?mode=lan&host=192.168.1.7&port=99999&secret=123456") == null, "bad port");
        check(QrPayload.decodeURI("tabmon://connect?mode=lan&host=192.168.1.7&port=47910&secret=%GG123456") == null, "bad percent escape");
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
