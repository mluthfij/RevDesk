package com.revdesk.client;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Pure Java model and serializer for saved Mac hosts (LAN subnets, ZeroTier, WireGuard).
 *
 * <p>Stores only label, normalized host/IP, port, and whether remote WAN defaults apply.
 * PINs and passphrases are never accepted or written here.
 */
public final class SavedHostsStore {
    public static final int MAX_ENTRIES = 10;

    public static final class Entry {
        public final String label;
        public final String host;
        public final int port;
        public final boolean remotePreset;

        public Entry(String label, String host, int port, boolean remotePreset) {
            this.host = Protocol.normalizeHost(host);
            this.port = port;
            this.remotePreset = remotePreset;
            String cleanLabel = sanitize(label);
            this.label = cleanLabel.isEmpty() ? this.host : cleanLabel;
        }

        public String displayText() {
            String lower = host.toLowerCase(java.util.Locale.US);
            String endpointText;
            if (lower.startsWith("wss://") || lower.startsWith("ws://")) {
                Protocol.Endpoint parsed = Protocol.parseEndpoint(host, port);
                endpointText = parsed != null ? parsed.displayHost() : host;
            } else {
                String hostText = host.indexOf(':') >= 0 ? "[" + host + "]" : host;
                endpointText = hostText + ":" + port;
            }
            String tag = remotePreset ? " · Remote" : "";
            return label + "\n" + endpointText + tag;
        }
    }

    private SavedHostsStore() {}

    private static String sanitize(String raw) {
        if (raw == null) return "";
        String cleaned = raw.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ').trim();
        return cleaned.length() > 48 ? cleaned.substring(0, 48) : cleaned;
    }

    public static String serialize(List<Entry> entries) {
        if (entries == null || entries.isEmpty()) return "";
        StringBuilder out = new StringBuilder();
        int limit = Math.min(entries.size(), MAX_ENTRIES);
        for (int i = 0; i < limit; i++) {
            Entry e = entries.get(i);
            if (e == null || e.host.isEmpty() || e.port < 1 || e.port > 65_535) continue;
            if (out.length() > 0) out.append('\n');
            out.append(sanitize(e.label)).append('\t')
                    .append(e.host.replace('\t', ' ').replace('\n', ' ')).append('\t')
                    .append(e.port).append('\t')
                    .append(e.remotePreset ? '1' : '0');
        }
        return out.toString();
    }

    public static List<Entry> deserialize(String raw) {
        if (raw == null || raw.isEmpty()) return new ArrayList<>();
        List<Entry> result = new ArrayList<>();
        String[] lines = raw.split("\n");
        for (String line : lines) {
            if (result.size() >= MAX_ENTRIES) break;
            if (line.isEmpty()) continue;
            String[] parts = line.split("\t", -1);
            if (parts.length != 4) continue;
            String host = Protocol.normalizeHost(parts[1]);
            int port;
            try {
                port = Integer.parseInt(parts[2]);
            } catch (NumberFormatException e) {
                continue;
            }
            if (host.isEmpty() || port < 1 || port > 65_535) continue;
            boolean remote = "1".equals(parts[3]);
            result.add(new Entry(parts[0], host, port, remote));
        }
        return result;
    }

    public static List<Entry> upsert(List<Entry> existing, Entry entry) {
        if (entry == null || entry.host.isEmpty() || entry.port < 1 || entry.port > 65_535) {
            return existing == null ? new ArrayList<Entry>() : new ArrayList<>(existing);
        }
        List<Entry> next = new ArrayList<>();
        next.add(entry);
        if (existing != null) {
            for (Entry item : existing) {
                if (item.port == entry.port && item.host.equalsIgnoreCase(entry.host)) continue;
                next.add(item);
                if (next.size() >= MAX_ENTRIES) break;
            }
        }
        return next;
    }

    public static List<Entry> remove(List<Entry> existing, String host, int port) {
        if (existing == null || existing.isEmpty()) return Collections.emptyList();
        String normalized = Protocol.normalizeHost(host);
        List<Entry> next = new ArrayList<>();
        for (Entry item : existing) {
            if (item.port == port && item.host.equalsIgnoreCase(normalized)) continue;
            next.add(item);
        }
        return next;
    }
}
