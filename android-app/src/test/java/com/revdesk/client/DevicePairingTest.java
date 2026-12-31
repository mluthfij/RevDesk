package com.revdesk.client;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** Zero-dependency JVM test for remembered-Mac pairing (wire layout, key vector, store). */
public final class DevicePairingTest {
    private static int passed;

    public static void main(String[] args) {
        keyVectorMatchesSwiftAndPython();
        helloIdentityLayout();
        challengeAndAuthOkParsing();
        storeRoundTripAndOrdering();
        kindOfEndpoints();
        discoveredMacMatching();
        rememberedRoutes();
        mergeRoutesAndKinds();
        hostRoutesDecodeAndValidation();
        System.out.println("OK: " + passed + " device pairing tests passed");
    }

    private static byte[] seq(int start) {
        byte[] b = new byte[16];
        for (int i = 0; i < 16; i++) b[i] = (byte) (start + i);
        return b;
    }

    private static void keyVectorMatchesSwiftAndPython() {
        byte[] nonce = new byte[32];
        Arrays.fill(nonce, (byte) 1);
        byte[] key = DevicePairing.deriveDeviceKey("123456", nonce, seq(0), seq(0xA0));
        check("0d16cd1ce71cedd9252f6435c0e01f828b8bebcc43d8285135d166639dd0d916".equals(DevicePairing.hex(key)),
                "device key vector");
        byte[] proof = DevicePairing.computeProof(key, nonce);
        check(proof.length == 32 && !Arrays.equals(proof, Protocol.computeAuthProof("123456", nonce)),
                "device proof differs from PIN proof");
        ok("key vector matches Swift/Python, proof shape");
    }

    private static void helloIdentityLayout() {
        byte[] base = Protocol.encodeHello(0, 1280, 800, 60, 2500, Protocol.TRANSPORT_TCP, DevicePairing.CAP_PAIRING);
        byte[] hello = DevicePairing.appendIdentity(base, seq(0), "SM-T285");
        check(hello.length == 11 + 16 + 1 + 7, "hello length");
        check(hello[10] == DevicePairing.CAP_PAIRING, "caps byte");
        check(Arrays.equals(Arrays.copyOfRange(hello, 11, 27), seq(0)), "device id");
        check(hello[27] == 7, "name length");
        check("SM-T285".equals(new String(hello, 28, 7, StandardCharsets.UTF_8)), "name");
        byte[] longName = DevicePairing.appendIdentity(base, seq(0), "ééééééééééééééééééééééééééééé"); // 58 bytes
        check((longName[27] & 0xFF) <= DevicePairing.MAX_DEVICE_NAME_BYTES && (longName[27] & 1) == 0, "utf8 cut");
        ok("HELLO identity layout");
    }

    private static void challengeAndAuthOkParsing() {
        byte[] plain = new byte[32];
        check(DevicePairing.parseChallenge(plain) == null, "plain challenge");
        byte[] ext = Arrays.copyOf(plain, 49);
        ext[32] = 1;
        System.arraycopy(seq(0xA0), 0, ext, 33, 16);
        DevicePairing.Challenge c = DevicePairing.parseChallenge(ext);
        check(c != null && c.knownDevice && Arrays.equals(c.hostId, seq(0xA0)) && c.nonce.length == 32, "ext challenge");

        byte[] name = "RevDesk @ Mac".getBytes(StandardCharsets.UTF_8);
        byte[] ok = new byte[16 + 1 + 16 + 1 + name.length];
        ok[13] = (byte) Protocol.TRANSPORT_TCP;
        ok[16] = (byte) DevicePairing.STATUS_NEWLY_PAIRED;
        System.arraycopy(seq(0xA0), 0, ok, 17, 16);
        ok[33] = (byte) name.length;
        System.arraycopy(name, 0, ok, 34, name.length);
        DevicePairing.AuthOkPairing p = DevicePairing.parseAuthOk(ok, ok.length);
        check(p != null && p.status == DevicePairing.STATUS_NEWLY_PAIRED && "RevDesk @ Mac".equals(p.hostName)
                && Arrays.equals(p.hostId, seq(0xA0)), "auth ok pairing");
        check(DevicePairing.parseAuthOk(ok, 16) == null, "old AUTH_OK has no pairing");
        ok("CHALLENGE / AUTH_OK extensions");
    }

    private static void storeRoundTripAndOrdering() {
        String key = DevicePairing.hex(new byte[32]);
        List<PairedMacsStore.Entry> list = new ArrayList<>();
        list = PairedMacsStore.upsert(list, new PairedMacsStore.Entry(DevicePairing.hex(seq(0)), "Mac\tKantor",
                key, 1000, 1000, "127.0.0.1", 47910, "USB", false));
        list = PairedMacsStore.upsert(list, new PairedMacsStore.Entry(DevicePairing.hex(seq(1)), "Home Mac",
                key, 2000, 5000, "wss://x.trycloudflare.com", 443, "WSS", true));
        List<PairedMacsStore.Entry> back = PairedMacsStore.parse(PairedMacsStore.serialize(list));
        check(back.size() == 2, "round trip size");
        check("Home Mac".equals(PairedMacsStore.sorted(back).get(0).name), "most recent first");
        PairedMacsStore.Entry kantor = PairedMacsStore.find(back, DevicePairing.hex(seq(0)));
        check(kantor != null && "Mac\tKantor".equals(kantor.name) && "USB".equals(kantor.lastKind)
                && kantor.lastPort == 47910, "fields");
        back = PairedMacsStore.remove(back, DevicePairing.hex(seq(0)));
        check(back.size() == 1 && PairedMacsStore.find(back, DevicePairing.hex(seq(0))) == null, "remove");
        check(PairedMacsStore.parse("garbage\nx\ty").isEmpty(), "corrupt input");
        ok("store round trip, ordering, remove");
    }

    private static void kindOfEndpoints() {
        check("USB".equals(PairedMacsStore.kindOf(Protocol.parseEndpoint("127.0.0.1", 47910), false)), "usb");
        check("LAN".equals(PairedMacsStore.kindOf(Protocol.parseEndpoint("192.168.88.117", 47910), false)), "lan");
        check("VPN".equals(PairedMacsStore.kindOf(Protocol.parseEndpoint("100.70.1.2", 47910), false)), "cgnat");
        check("VPN".equals(PairedMacsStore.kindOf(Protocol.parseEndpoint("10.213.157.167", 47910), true)), "remote");
        check("WSS".equals(PairedMacsStore.kindOf(Protocol.parseEndpoint("wss://a.example.com", 443), false)), "wss");
        ok("connection kind labels");
    }

    private static void discoveredMacMatching() {
        String key = DevicePairing.hex(new byte[32]);
        String id = DevicePairing.hex(seq(0x10));
        PairedMacsStore.Entry home = new PairedMacsStore.Entry(id, "RevDesk @ Upi", key, 1, 1, "192.168.1.40", 47910, "LAN", false);
        // New hosts advertise their pairing id: it decides, whatever the Bonjour name or address.
        check(PairedMacsStore.matchesDiscovered(home, id, "RevDesk @ Upi"), "same id");
        check(PairedMacsStore.matchesDiscovered(home, id.toUpperCase(java.util.Locale.US), "Renamed"), "id beats name, any case");
        check(!PairedMacsStore.matchesDiscovered(home, DevicePairing.hex(seq(0x20)), "RevDesk @ Upi"), "other id, same name");
        // Older hosts: fall back to the name the Mac reported when it was paired.
        check(PairedMacsStore.matchesDiscovered(home, "", "RevDesk @ Upi"), "name fallback");
        check(!PairedMacsStore.matchesDiscovered(home, "", "RevDesk @ Kantor"), "other name");
        check(!PairedMacsStore.matchesDiscovered(null, id, "x"), "no entry");
        // Only LAN Macs are looked up over Bonjour.
        check(PairedMacsStore.findsOnLan(home), "lan entry");
        check(PairedMacsStore.findsOnLan(new PairedMacsStore.Entry(id, "Mac", key, 1, 1, "", 0, "", false)), "never connected");
        check(!PairedMacsStore.findsOnLan(home.withLastEndpoint("127.0.0.1", 47910, "USB", false, 2)), "usb");
        check(!PairedMacsStore.findsOnLan(home.withLastEndpoint("100.70.1.2", 47910, "VPN", true, 2)), "vpn");
        check(!PairedMacsStore.findsOnLan(home.withLastEndpoint("wss://a.example.com", 443, "WSS", true, 2)), "wss");
        ok("paired Mac matched to Bonjour by id, name fallback, LAN only");
    }

    private static void rememberedRoutes() {
        java.util.List<ControlClient.Route> routes = java.util.Arrays.asList(
                new ControlClient.Route(Protocol.parseEndpoint("127.0.0.1", 47910), true, false),
                new ControlClient.Route(Protocol.parseEndpoint("192.168.1.42", 47910), false, false),
                new ControlClient.Route(Protocol.parseEndpoint("wss://abc.trycloudflare.com", 443), true, true));
        PairedMacsStore.Entry e = new PairedMacsStore.Entry(DevicePairing.hex(seq(2)), "Mac", DevicePairing.hex(new byte[32]),
                1, 1, "127.0.0.1", 47910, "USB", false).withRoutes(PairedMacsStore.encodeRoutes(routes));
        java.util.List<PairedMacsStore.Entry> back = PairedMacsStore.parse(
                PairedMacsStore.serialize(java.util.Collections.singletonList(e)));
        check(back.size() == 1, "entry with routes parsed");
        java.util.List<ControlClient.Route> again = PairedMacsStore.decodeRoutes(back.get(0).routes);
        check(again.size() == 3 && again.get(2).endpoint.useWebSocket && again.get(2).remote
                && !again.get(1).tcp && again.get(0).tcp, "routes round trip with transport flags");
        // A Bonjour-found LAN address goes first, then the remembered ones without duplicates.
        java.util.List<ControlClient.Route> order = PairedMacsStore.routesToTry(back.get(0),
                new ControlClient.Route(Protocol.parseEndpoint("192.168.1.42", 47910), false, false));
        check(order.size() == 3 && "192.168.1.42".equals(order.get(0).endpoint.host)
                && "127.0.0.1".equals(order.get(1).endpoint.host), "routesToTry order and dedup");
        // Lines saved before routes existed still load.
        String old = PairedMacsStore.serialize(java.util.Collections.singletonList(e));
        old = old.substring(0, old.lastIndexOf('\t')) + "\n";
        check(PairedMacsStore.parse(old).size() == 1 && PairedMacsStore.parse(old).get(0).routes.isEmpty(), "old format");
        ok("remembered routes for saved Macs");
    }

    private static void mergeRoutesAndKinds() {
        ControlClient.Route lanOld = new ControlClient.Route(Protocol.parseEndpoint("192.168.1.42", 47910), false, false);
        ControlClient.Route lanNew = new ControlClient.Route(Protocol.parseEndpoint("192.168.1.99", 47910), false, false);
        ControlClient.Route usb = new ControlClient.Route(Protocol.parseEndpoint("127.0.0.1", 47910), true, false);
        ControlClient.Route wss = new ControlClient.Route(Protocol.parseEndpoint("wss://relay.example.workers.dev/", 443), true, true);

        // Pair on LAN, then learn WSS and USB: all three stay known and ordered USB -> LAN -> WSS.
        String merged = PairedMacsStore.mergeRoutes("", java.util.Collections.singletonList(lanOld), false);
        merged = PairedMacsStore.mergeRoutes(merged, java.util.Arrays.asList(wss, usb), true);
        List<ControlClient.Route> decoded = PairedMacsStore.decodeRoutes(merged);
        check(decoded.size() == 3
                && "127.0.0.1".equals(decoded.get(0).endpoint.host)
                && "192.168.1.42".equals(decoded.get(1).endpoint.host)
                && decoded.get(2).endpoint.useWebSocket, "ordered USB -> LAN -> WSS");

        // Host moves to a new DHCP LAN IP with tunnel temporarily off: LAN updates, WSS & USB survive.
        merged = PairedMacsStore.mergeRoutes(merged, java.util.Collections.singletonList(lanNew), true);
        decoded = PairedMacsStore.decodeRoutes(merged);
        check(decoded.size() == 3
                && "127.0.0.1".equals(decoded.get(0).endpoint.host)
                && "192.168.1.99".equals(decoded.get(1).endpoint.host)
                && decoded.get(2).endpoint.useWebSocket, "DHCP LAN replaced while WSS and USB stay");

        PairedMacsStore.Entry e = new PairedMacsStore.Entry(DevicePairing.hex(seq(3)), "Mac",
                DevicePairing.hex(new byte[32]), 1, 1, "192.168.1.99", 47910, "LAN", false, merged);
        check(java.util.Arrays.asList("USB", "LAN", "WSS").equals(PairedMacsStore.routeKinds(e)), "routeKinds summary");
        ok("mergeRoutes preserves WSS/USB and replaces stale LAN DHCP");
    }

    private static void hostRoutesDecodeAndValidation() {
        byte[] usbHost = "127.0.0.1".getBytes(StandardCharsets.UTF_8);
        byte[] lanHost = "192.168.1.42".getBytes(StandardCharsets.UTF_8);
        byte[] wssHost = "wss://relay.example.workers.dev/".getBytes(StandardCharsets.UTF_8);
        byte[] buf = new byte[1 + 5 + usbHost.length + 5 + lanHost.length + 5 + wssHost.length];
        int pos = 0;
        buf[pos++] = 3;
        buf[pos++] = Protocol.ROUTE_USB;
        Protocol.putU16(buf, pos, 47910); pos += 2;
        Protocol.putU16(buf, pos, usbHost.length); pos += 2;
        System.arraycopy(usbHost, 0, buf, pos, usbHost.length); pos += usbHost.length;
        buf[pos++] = Protocol.ROUTE_LAN;
        Protocol.putU16(buf, pos, 47910); pos += 2;
        Protocol.putU16(buf, pos, lanHost.length); pos += 2;
        System.arraycopy(lanHost, 0, buf, pos, lanHost.length); pos += lanHost.length;
        buf[pos++] = Protocol.ROUTE_WSS;
        Protocol.putU16(buf, pos, 443); pos += 2;
        Protocol.putU16(buf, pos, wssHost.length); pos += 2;
        System.arraycopy(wssHost, 0, buf, pos, wssHost.length); pos += wssHost.length;
        try {
            List<Protocol.HostRoute> routes = Protocol.decodeHostRoutes(buf, pos);
            check(routes.size() == 3
                    && routes.get(0).kind == Protocol.ROUTE_USB
                    && routes.get(1).kind == Protocol.ROUTE_LAN
                    && routes.get(2).kind == Protocol.ROUTE_WSS, "decoded 3 routes");
        } catch (Protocol.WireFormatException ex) {
            throw new AssertionError("unexpected decode error", ex);
        }

        // Reject insecure ws:// in MSG_HOST_ROUTES.
        byte[] badWss = "ws://evil.example.com/".getBytes(StandardCharsets.UTF_8);
        byte[] badBuf = new byte[1 + 5 + badWss.length];
        badBuf[0] = 1;
        badBuf[1] = Protocol.ROUTE_WSS;
        Protocol.putU16(badBuf, 2, 80);
        Protocol.putU16(badBuf, 4, badWss.length);
        System.arraycopy(badWss, 0, badBuf, 6, badWss.length);
        boolean rejected = false;
        try {
            Protocol.decodeHostRoutes(badBuf, badBuf.length);
        } catch (Protocol.WireFormatException ex) {
            rejected = true;
        }
        check(rejected, "ws:// rejected");

        // Reject non-loopback USB in MSG_HOST_ROUTES.
        byte[] badUsb = "192.168.1.42".getBytes(StandardCharsets.UTF_8);
        byte[] badUsbBuf = new byte[1 + 5 + badUsb.length];
        badUsbBuf[0] = 1;
        badUsbBuf[1] = Protocol.ROUTE_USB;
        Protocol.putU16(badUsbBuf, 2, 47910);
        Protocol.putU16(badUsbBuf, 4, badUsb.length);
        System.arraycopy(badUsb, 0, badUsbBuf, 6, badUsb.length);
        rejected = false;
        try {
            Protocol.decodeHostRoutes(badUsbBuf, badUsbBuf.length);
        } catch (Protocol.WireFormatException ex) {
            rejected = true;
        }
        check(rejected, "non-loopback usb rejected");
        ok("MSG_HOST_ROUTES decode and validation");
    }

    private static void check(boolean condition, String what) {
        if (!condition) throw new AssertionError("FAILED: " + what);
    }

    private static void ok(String name) {
        passed++;
        System.out.println("  ok   " + name);
    }
}
