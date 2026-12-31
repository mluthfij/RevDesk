package com.revdesk.client;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;

/**
 * Macs this tablet is paired with (device key per Mac), kept in app-private SharedPreferences as
 * one line per Mac. No android.* imports, so it is unit-tested on the desktop JVM.
 */
public final class PairedMacsStore {
    public static final int MAX_ENTRIES = 8;

    public static final class Entry {
        public final String hostIdHex;
        public final String name;
        public final String keyHex;
        public final long pairedAtMs;
        public final long lastUsedMs;
        /** Last endpoint that worked: host (IP, 127.0.0.1 or wss:// URL) and port. */
        public final String lastHost;
        public final int lastPort;
        /** "USB", "LAN", "VPN" or "WSS". */
        public final String lastKind;
        public final boolean remotePreset;
        /** Every route the Mac offered (all-in-one QR), see {@link #encodeRoutes}; "" when unknown. */
        public final String routes;

        public Entry(String hostIdHex, String name, String keyHex, long pairedAtMs, long lastUsedMs,
                String lastHost, int lastPort, String lastKind, boolean remotePreset) {
            this(hostIdHex, name, keyHex, pairedAtMs, lastUsedMs, lastHost, lastPort, lastKind, remotePreset, "");
        }

        public Entry(String hostIdHex, String name, String keyHex, long pairedAtMs, long lastUsedMs,
                String lastHost, int lastPort, String lastKind, boolean remotePreset, String routes) {
            this.routes = routes == null ? "" : routes;
            this.hostIdHex = hostIdHex;
            this.name = name == null || name.trim().isEmpty() ? "Mac" : name.trim();
            this.keyHex = keyHex;
            this.pairedAtMs = pairedAtMs;
            this.lastUsedMs = lastUsedMs;
            this.lastHost = lastHost == null ? "" : lastHost;
            this.lastPort = lastPort;
            this.lastKind = lastKind == null ? "" : lastKind;
            this.remotePreset = remotePreset;
        }

        public Entry withLastEndpoint(String host, int port, String kind, boolean remote, long nowMs) {
            return new Entry(hostIdHex, name, keyHex, pairedAtMs, nowMs, host, port, kind, remote, routes);
        }

        public Entry withName(String newName) {
            return new Entry(hostIdHex, newName, keyHex, pairedAtMs, lastUsedMs, lastHost, lastPort, lastKind, remotePreset, routes);
        }

        public Entry withRoutes(String newRoutes) {
            return new Entry(hostIdHex, name, keyHex, pairedAtMs, lastUsedMs, lastHost, lastPort, lastKind, remotePreset, newRoutes);
        }
    }

    private PairedMacsStore() {}

    /** "USB" for loopback (adb reverse), "WSS" for tunnels, "VPN" for overlay ranges, else "LAN". */
    public static String kindOf(Protocol.Endpoint endpoint, boolean remoteMode) {
        if (endpoint == null) return "";
        if (endpoint.useWebSocket) return "WSS";
        if (Protocol.isLoopbackHost(endpoint.host)) return "USB";
        String h = endpoint.host;
        if (h.startsWith("100.")) {
            String[] parts = h.split("\\.");
            try {
                int b = Integer.parseInt(parts[1]);
                if (b >= 64 && b <= 127) return "VPN";
            } catch (RuntimeException ignored) {
                // not an IPv4 literal
            }
        }
        if ((h.contains(":") && h.toLowerCase(java.util.Locale.US).startsWith("fd")) || remoteMode) return "VPN";
        return "LAN";
    }

    /**
     * Whether a Mac found over Bonjour is this paired Mac. Hosts that advertise their pairing id
     * ({@code id} in the TXT record) match on it; older hosts fall back to the Bonjour name, which
     * is the name the Mac reported when it was paired.
     */
    public static boolean matchesDiscovered(Entry entry, String discoveredIdHex, String serviceName) {
        if (entry == null) return false;
        if (discoveredIdHex != null && !discoveredIdHex.isEmpty()) return discoveredIdHex.equalsIgnoreCase(entry.hostIdHex);
        return serviceName != null && serviceName.trim().equals(entry.name);
    }

    /** Only Macs last reached on the LAN can be found over Bonjour; USB, VPN and WSS go straight to the saved endpoint. */
    public static boolean findsOnLan(Entry entry) {
        return entry != null && (entry.lastKind.isEmpty() || "LAN".equals(entry.lastKind));
    }

    public static Entry find(List<Entry> entries, String hostIdHex) {
        for (Entry e : entries) if (e.hostIdHex.equals(hostIdHex)) return e;
        return null;
    }

    /** Most recently used first. */
    public static List<Entry> sorted(List<Entry> entries) {
        List<Entry> copy = new ArrayList<>(entries);
        Collections.sort(copy, new Comparator<Entry>() {
            @Override
            public int compare(Entry a, Entry b) {
                return Long.compare(Math.max(b.lastUsedMs, b.pairedAtMs), Math.max(a.lastUsedMs, a.pairedAtMs));
            }
        });
        return copy;
    }

    public static List<Entry> upsert(List<Entry> entries, Entry entry) {
        List<Entry> out = new ArrayList<>();
        out.add(entry);
        for (Entry e : sorted(entries)) {
            if (!e.hostIdHex.equals(entry.hostIdHex) && out.size() < MAX_ENTRIES) out.add(e);
        }
        return out;
    }

    public static List<Entry> remove(List<Entry> entries, String hostIdHex) {
        List<Entry> out = new ArrayList<>();
        for (Entry e : entries) if (!e.hostIdHex.equals(hostIdHex)) out.add(e);
        return out;
    }

    public static String serialize(List<Entry> entries) {
        StringBuilder sb = new StringBuilder();
        for (Entry e : entries) {
            sb.append(e.hostIdHex).append('\t')
                    .append(DevicePairing.hex(e.name.getBytes(StandardCharsets.UTF_8))).append('\t')
                    .append(e.keyHex).append('\t')
                    .append(e.pairedAtMs).append('\t')
                    .append(e.lastUsedMs).append('\t')
                    .append(DevicePairing.hex(e.lastHost.getBytes(StandardCharsets.UTF_8))).append('\t')
                    .append(e.lastPort).append('\t')
                    .append(e.lastKind).append('\t')
                    .append(e.remotePreset ? '1' : '0').append('\t')
                    .append(DevicePairing.hex(e.routes.getBytes(StandardCharsets.UTF_8))).append('\n');
        }
        return sb.toString();
    }

    private static String routesColumn(String[] f) {
        if (f.length < 10) return ""; // saved before routes were remembered
        byte[] bytes = DevicePairing.unhex(f[9]);
        return bytes == null ? "" : new String(bytes, StandardCharsets.UTF_8);
    }

    /** One line per route: host, port, tcp (0/1), remote (0/1), tab-separated. */
    public static String encodeRoutes(List<ControlClient.Route> routes) {
        StringBuilder sb = new StringBuilder();
        for (ControlClient.Route r : routes) {
            String host = r.endpoint.useWebSocket ? r.endpoint.displayHost() : r.endpoint.host;
            sb.append(host).append('\t').append(r.endpoint.port).append('\t')
                    .append(r.tcp ? '1' : '0').append('\t').append(r.remote ? '1' : '0').append('\n');
        }
        return sb.toString();
    }

    public static List<ControlClient.Route> decodeRoutes(String text) {
        List<ControlClient.Route> out = new ArrayList<>();
        if (text == null) return out;
        for (String line : text.split("\n")) {
            String[] f = line.split("\t", -1);
            if (f.length != 4) continue;
            try {
                Protocol.Endpoint e = Protocol.parseEndpoint(f[0], Integer.parseInt(f[1]));
                if (e != null) out.add(new ControlClient.Route(e, "1".equals(f[2]), "1".equals(f[3])));
            } catch (RuntimeException ignored) {
                // skip a corrupt route
            }
        }
        return out;
    }

    private static int routeRank(ControlClient.Route r) {
        if (r.endpoint.useWebSocket) return 3;
        if (Protocol.isLoopbackHost(r.endpoint.host)) return 0;
        return r.remote ? 2 : 1;
    }

    public static String routeKindOf(ControlClient.Route r) {
        return kindOf(r.endpoint, r.remote);
    }

    /**
     * Merges newly learned or working routes into an existing encoded route list, deduped by
     * normalized endpoint and ordered fastest-first (USB, LAN, VPN, WSS). When
     * {@code replaceMatchingModes} is true, stale entries for any mode present in {@code incoming}
     * (e.g. an old DHCP LAN IP) are replaced while untouched modes (e.g. a saved WSS URL) are kept.
     */
    public static String mergeRoutes(String existingText, List<ControlClient.Route> incoming,
            boolean replaceMatchingModes) {
        List<ControlClient.Route> existing = decodeRoutes(existingText);
        List<ControlClient.Route> merged = new ArrayList<>();
        if (replaceMatchingModes && incoming != null && !incoming.isEmpty()) {
            java.util.Set<Integer> replacedRanks = new java.util.HashSet<>();
            for (ControlClient.Route r : incoming) replacedRanks.add(routeRank(r));
            for (ControlClient.Route r : existing) {
                if (!replacedRanks.contains(routeRank(r))) merged.add(r);
            }
        } else {
            merged.addAll(existing);
        }
        if (incoming != null) {
            for (ControlClient.Route r : incoming) {
                boolean dup = false;
                for (int i = 0; i < merged.size(); i++) {
                    ControlClient.Route m = merged.get(i);
                    if (m.endpoint.displayHost().equals(r.endpoint.displayHost()) && m.endpoint.port == r.endpoint.port) {
                        merged.set(i, r);
                        dup = true;
                        break;
                    }
                }
                if (!dup) merged.add(r);
            }
        }
        Collections.sort(merged, new Comparator<ControlClient.Route>() {
            @Override
            public int compare(ControlClient.Route a, ControlClient.Route b) {
                return Integer.compare(routeRank(a), routeRank(b));
            }
        });
        return encodeRoutes(merged);
    }

    /** Distinct route kinds known for this Mac, ordered fastest-first (USB, LAN, VPN, WSS). */
    public static List<String> routeKinds(Entry entry) {
        java.util.Set<String> seen = new java.util.HashSet<>();
        if (entry != null) {
            if (!entry.lastKind.isEmpty()) seen.add(entry.lastKind);
            for (ControlClient.Route r : decodeRoutes(entry.routes)) {
                String kind = routeKindOf(r);
                if (!kind.isEmpty()) seen.add(kind);
            }
        }
        List<String> out = new ArrayList<>();
        for (String kind : new String[] {"USB", "LAN", "VPN", "WSS"}) {
            if (seen.contains(kind)) out.add(kind);
        }
        return out;
    }

    /**
     * Routes to try for a saved Mac: {@code first} (e.g. where Bonjour found it, or the last route
     * that worked) and then every other remembered route, without duplicates.
     */
    public static List<ControlClient.Route> routesToTry(Entry entry, ControlClient.Route first) {
        List<ControlClient.Route> out = new ArrayList<>();
        if (first != null) out.add(first);
        for (ControlClient.Route r : decodeRoutes(entry.routes)) {
            boolean dup = false;
            for (ControlClient.Route o : out) {
                dup |= o.endpoint.displayHost().equals(r.endpoint.displayHost()) && o.endpoint.port == r.endpoint.port;
            }
            if (!dup) out.add(r);
        }
        return out;
    }

    public static List<Entry> parse(String raw) {
        List<Entry> out = new ArrayList<>();
        if (raw == null) return out;
        for (String line : raw.split("\n")) {
            String[] f = line.split("\t", -1);
            if (f.length < 9) continue;
            try {
                byte[] id = DevicePairing.unhex(f[0]);
                byte[] key = DevicePairing.unhex(f[2]);
                byte[] name = DevicePairing.unhex(f[1]);
                byte[] host = DevicePairing.unhex(f[5]);
                if (id == null || id.length != DevicePairing.ID_SIZE || key == null || key.length != 32
                        || name == null || host == null) {
                    continue;
                }
                out.add(new Entry(f[0], new String(name, StandardCharsets.UTF_8), f[2], Long.parseLong(f[3]),
                        Long.parseLong(f[4]), new String(host, StandardCharsets.UTF_8), Integer.parseInt(f[6]),
                        f[7], "1".equals(f[8]), routesColumn(f)));
            } catch (RuntimeException ignored) {
                // skip a corrupt line
            }
            if (out.size() >= MAX_ENTRIES) break;
        }
        return out;
    }
}
