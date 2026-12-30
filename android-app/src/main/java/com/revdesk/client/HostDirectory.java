package com.revdesk.client;

import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/**
 * Pure Java helpers for the Android home hub: local display aliases that survive host reconnects,
 * the one-time auto-connect default-off migration, and honest host reachability status labels.
 */
public final class HostDirectory {
    public static final String PREF_AUTO_CONNECT = "auto_connect";
    public static final String PREF_AUTO_CONNECT_V2 = "auto_connect_v2";
    public static final String PREF_HOST_ALIASES = "host_aliases";
    public static final int MAX_ALIAS_LENGTH = 48;

    public static final int STATUS_OFFLINE = 0;
    public static final int STATUS_READY = 1;
    public static final int STATUS_ONLINE = 2;
    public static final int STATUS_CONNECTED = 3;

    private HostDirectory() {}

    /**
     * Auto-connect defaults to false on fresh installs and resets once for upgrades from earlier
     * versions where the old default was true. Once migrated, an explicit opt-in is honored.
     */
    public static boolean shouldAutoConnect(boolean migrated, boolean storedValue) {
        return migrated && storedValue;
    }

    public static String normalizeAlias(String raw) {
        if (raw == null) return "";
        String cleaned = raw.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ').trim();
        while (cleaned.contains("  ")) cleaned = cleaned.replace("  ", " ");
        if (cleaned.length() > MAX_ALIAS_LENGTH) {
            int end = MAX_ALIAS_LENGTH;
            if (Character.isHighSurrogate(cleaned.charAt(end - 1))) end--;
            cleaned = cleaned.substring(0, end).trim();
        }
        return cleaned;
    }

    public static String resolveDisplayName(String hostIdHex, String fallbackName, Map<String, String> aliases) {
        if (aliases != null && hostIdHex != null && !hostIdHex.isEmpty()) {
            String alias = aliases.get(hostIdHex.toLowerCase(Locale.US));
            if (alias != null && !alias.isEmpty()) return alias;
        }
        String fallback = normalizeAlias(fallbackName);
        return fallback.isEmpty() ? "Host" : fallback;
    }

    public static Map<String, String> withAlias(Map<String, String> existing, String hostIdHex, String rawAlias) {
        Map<String, String> next = new LinkedHashMap<>();
        if (existing != null) next.putAll(existing);
        if (hostIdHex == null || hostIdHex.isEmpty()) return next;
        String key = hostIdHex.toLowerCase(Locale.US);
        String alias = normalizeAlias(rawAlias);
        if (alias.isEmpty()) {
            next.remove(key);
        } else {
            next.put(key, alias);
        }
        return next;
    }

    public static Map<String, String> withoutAlias(Map<String, String> existing, String hostIdHex) {
        Map<String, String> next = new LinkedHashMap<>();
        if (existing != null) next.putAll(existing);
        if (hostIdHex != null && !hostIdHex.isEmpty()) next.remove(hostIdHex.toLowerCase(Locale.US));
        return next;
    }

    public static String serializeAliases(Map<String, String> aliases) {
        if (aliases == null || aliases.isEmpty()) return "";
        StringBuilder out = new StringBuilder();
        for (Map.Entry<String, String> entry : aliases.entrySet()) {
            String key = entry.getKey();
            String value = normalizeAlias(entry.getValue());
            if (key == null || key.isEmpty() || value.isEmpty()) continue;
            out.append(key.toLowerCase(Locale.US)).append('\t')
                    .append(DevicePairing.hex(value.getBytes(StandardCharsets.UTF_8))).append('\n');
        }
        return out.toString();
    }

    public static Map<String, String> parseAliases(String raw) {
        Map<String, String> out = new LinkedHashMap<>();
        if (raw == null || raw.isEmpty()) return out;
        for (String line : raw.split("\n")) {
            if (line.isEmpty()) continue;
            String[] parts = line.split("\t", -1);
            if (parts.length != 2) continue;
            byte[] idBytes = DevicePairing.unhex(parts[0]);
            byte[] nameBytes = DevicePairing.unhex(parts[1]);
            if (idBytes == null || idBytes.length != DevicePairing.ID_SIZE || nameBytes == null) continue;
            String alias = normalizeAlias(new String(nameBytes, StandardCharsets.UTF_8));
            if (!alias.isEmpty()) out.put(parts[0].toLowerCase(Locale.US), alias);
        }
        return out;
    }

    /**
     * Resolves truthful status: remote/USB endpoints that Bonjour cannot probe show Saved rather
     * than falsely claiming Offline.
     */
    public static int statusOf(boolean connected, boolean discoveredOnLan, String kind) {
        if (connected) return STATUS_CONNECTED;
        if (discoveredOnLan) return STATUS_ONLINE;
        if (kind != null && ("VPN".equals(kind) || "WSS".equals(kind) || "USB".equals(kind))) {
            return STATUS_READY;
        }
        return STATUS_OFFLINE;
    }

    public static String statusLabel(int status) {
        switch (status) {
            case STATUS_CONNECTED: return "Connected";
            case STATUS_ONLINE: return "Online";
            case STATUS_READY: return "Saved";
            default: return "Offline";
        }
    }

    public static String endpointSummary(String host, int port, String kind) {
        if ("USB".equals(kind)) return "USB cable · :" + port;
        if (host == null || host.isEmpty()) return kind == null || kind.isEmpty() ? "" : kind;
        String lower = host.toLowerCase(Locale.US);
        String addr;
        if (lower.startsWith("wss://") || lower.startsWith("ws://")) {
            addr = host;
        } else {
            String formatted = host.indexOf(':') >= 0 ? "[" + host + "]" : host;
            addr = port > 0 ? formatted + ":" + port : formatted;
        }
        return (kind == null || kind.isEmpty()) ? addr : kind + " · " + addr;
    }
}
