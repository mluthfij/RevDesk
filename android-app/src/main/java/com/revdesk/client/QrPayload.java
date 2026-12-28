package com.revdesk.client;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * Pure Java parser for RevDesk QR pairing URIs (byte-for-byte parity with mac-host QrPayload.swift).
 * Format: {@code revdesk://connect?mode=<lan|remote|wss|usb>&host=<host-or-wss-url>&port=<port>&secret=<secret>},
 * optionally followed by every route the Mac is reachable on: {@code &r=<mode>,<host>,<port>} (repeated,
 * host percent-encoded). {@link #routes} lists them in the order to try; mode/host/port are the first.
 */
public final class QrPayload {
    public static final String MODE_LAN = "lan";
    public static final String MODE_REMOTE = "remote";
    public static final String MODE_WSS = "wss";
    public static final String MODE_USB = "usb";

    public final String mode;
    public final String host;
    public final int port;
    public final String secret;
    public final boolean remoteMode;
    public final Protocol.Endpoint endpoint;
    /** Every route to try, in order; always contains at least this payload's own route. */
    public final List<QrPayload> routes;

    private QrPayload(String mode, String host, int port, String secret, boolean remoteMode, Protocol.Endpoint endpoint) {
        this(mode, host, port, secret, remoteMode, endpoint, null);
    }

    private QrPayload(String mode, String host, int port, String secret, boolean remoteMode, Protocol.Endpoint endpoint,
            List<QrPayload> routes) {
        this.mode = mode;
        this.host = host;
        this.port = port;
        this.secret = secret;
        this.remoteMode = remoteMode;
        this.endpoint = endpoint;
        this.routes = routes != null ? routes : Collections.singletonList(this);
    }

    public static QrPayload decodeURI(String raw) {
        if (raw == null) return null;
        String trimmed = raw.trim();
        if (trimmed.length() < 18 || !trimmed.toLowerCase(Locale.US).startsWith("revdesk://connect?")) {
            return null;
        }
        String query = trimmed.substring(trimmed.indexOf('?') + 1);
        Map<String, String> params = new HashMap<>();
        List<String> rawRoutes = new ArrayList<>();
        String[] pairs = query.split("&", -1);
        for (String pair : pairs) {
            int eq = pair.indexOf('=');
            if (eq <= 0) return null;
            String key = pair.substring(0, eq).toLowerCase(Locale.US);
            if ("r".equals(key)) {
                rawRoutes.add(pair.substring(eq + 1)); // fields are decoded one by one
                continue;
            }
            String val = percentDecode(pair.substring(eq + 1));
            if (val == null) return null;
            params.put(key, val);
        }

        String secret = params.get("secret");
        QrPayload primary = single(params.get("mode"), params.get("host"), params.get("port"), secret);
        if (rawRoutes.isEmpty() || secret == null) return primary;
        List<QrPayload> routes = new ArrayList<>();
        for (String rawRoute : rawRoutes) {
            String[] f = rawRoute.split(",", -1);
            if (f.length != 3) continue;
            String host = percentDecode(f[1]);
            QrPayload route = host == null ? null : single(f[0], host, f[2], secret);
            if (route == null) continue;
            boolean dup = false;
            for (QrPayload r : routes) {
                dup |= r.mode.equals(route.mode) && r.host.equals(route.host) && r.port == route.port;
            }
            if (!dup) routes.add(route);
        }
        if (routes.isEmpty()) return primary;
        QrPayload first = routes.get(0);
        List<QrPayload> frozen = Collections.unmodifiableList(routes);
        return new QrPayload(first.mode, first.host, first.port, secret, first.remoteMode, first.endpoint, frozen);
    }

    /** One route; null when invalid (bad mode/port, or a secret that route does not allow). */
    private static QrPayload single(String mode, String rawHost, String portRaw, String secret) {
        if (mode == null || rawHost == null || secret == null) return null;
        mode = mode.toLowerCase(Locale.US);
        if (!MODE_LAN.equals(mode) && !MODE_REMOTE.equals(mode) && !MODE_WSS.equals(mode) && !MODE_USB.equals(mode)) {
            return null;
        }

        int defaultPort = MODE_WSS.equals(mode) ? 443 : Protocol.DEFAULT_PORT;
        int port = defaultPort;
        if (portRaw != null && !portRaw.isEmpty()) {
            try {
                port = Integer.parseInt(portRaw);
            } catch (NumberFormatException e) {
                return null;
            }
            if (port < 1 || port > 65_535) return null;
        }

        if (MODE_WSS.equals(mode)) {
            if (!Protocol.isValidTunnelSecret(secret)) return null;
            Protocol.Endpoint ep = Protocol.parseEndpoint(rawHost, port);
            if (ep == null || !ep.useWebSocket) return null;
            return new QrPayload(MODE_WSS, ep.displayHost(), ep.port, secret, true, ep);
        }

        if (MODE_USB.equals(mode)) {
            if (!Protocol.isValidSecret(secret) || rawHost.indexOf('\r') >= 0 || rawHost.indexOf('\n') >= 0) {
                return null;
            }
            String host = Protocol.normalizeHost(rawHost);
            if (!Protocol.isLoopbackHost(host)) return null;
            Protocol.Endpoint ep = Protocol.parseEndpoint(host, port);
            if (ep == null || ep.useWebSocket) return null;
            return new QrPayload(MODE_USB, ep.host, ep.port, secret, false, ep);
        }

        if (!Protocol.isValidSecret(secret) || rawHost.indexOf('\r') >= 0 || rawHost.indexOf('\n') >= 0) {
            return null;
        }
        String host = Protocol.normalizeHost(rawHost);
        if (host.isEmpty()) return null;
        Protocol.Endpoint ep = Protocol.parseEndpoint(host, port);
        if (ep == null || ep.useWebSocket) return null;
        return new QrPayload(mode, ep.host, ep.port, secret, MODE_REMOTE.equals(mode), ep);
    }

    /** Strict RFC 3986 UTF-8 percent-decoder (unlike URLDecoder, keeps '+' literal). */
    private static String percentDecode(String input) {
        ByteArrayOutputStream out = new ByteArrayOutputStream(input.length());
        for (int i = 0; i < input.length(); i++) {
            char c = input.charAt(i);
            if (c == '%') {
                if (i + 2 >= input.length()) return null;
                int hi = hexDigit(input.charAt(i + 1));
                int lo = hexDigit(input.charAt(i + 2));
                if (hi < 0 || lo < 0) return null;
                out.write((hi << 4) | lo);
                i += 2;
            } else {
                out.write((byte) c);
            }
        }
        return new String(out.toByteArray(), StandardCharsets.UTF_8);
    }

    private static int hexDigit(char c) {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    }
}
