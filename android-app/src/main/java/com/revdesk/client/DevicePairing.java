package com.revdesk.client;

import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * Remembered-Mac pairing: an opt-in extension of the v1 handshake (see the Swift
 * {@code DevicePairing.swift} for the wire layout). Only sent when the tablet sets
 * {@link #CAP_PAIRING}; older hosts ignore the extra HELLO bytes and keep PIN-only auth.
 *
 * <p>After a correct PIN both sides derive the device key locally, so no new secret crosses the
 * wire: deviceKey = HMAC-SHA256(key = UTF-8(PIN), "revdesk-pair-v1" || nonce || deviceId || hostId).
 */
public final class DevicePairing {
    public static final int CAP_PAIRING = 1 << 2;
    public static final int ID_SIZE = 16;
    public static final int MAX_DEVICE_NAME_BYTES = 40;

    public static final int STATUS_NOT_SAVED = 0;
    public static final int STATUS_NEWLY_PAIRED = 1;
    public static final int STATUS_PAIRED = 2;

    private static final byte[] KEY_LABEL = "revdesk-pair-v1".getBytes(StandardCharsets.UTF_8);
    private static final byte[] AUTH_SUFFIX = "revdesk-v1".getBytes(StandardCharsets.UTF_8);

    private DevicePairing() {}

    /** HELLO = the 11 base bytes followed by deviceId(16) · nameLen(1) · name. */
    public static byte[] appendIdentity(byte[] hello, byte[] deviceId, String name) {
        byte[] nameBytes = utf8Prefix(name, MAX_DEVICE_NAME_BYTES);
        byte[] out = Arrays.copyOf(hello, hello.length + ID_SIZE + 1 + nameBytes.length);
        System.arraycopy(deviceId, 0, out, hello.length, ID_SIZE);
        out[hello.length + ID_SIZE] = (byte) nameBytes.length;
        System.arraycopy(nameBytes, 0, out, hello.length + ID_SIZE + 1, nameBytes.length);
        return out;
    }

    /** CHALLENGE from a pairing-aware host: nonce(32) · flags(1) · hostId(16). */
    public static final class Challenge {
        public final byte[] nonce;
        public final boolean knownDevice;
        public final byte[] hostId;

        Challenge(byte[] nonce, boolean knownDevice, byte[] hostId) {
            this.nonce = nonce;
            this.knownDevice = knownDevice;
            this.hostId = hostId;
        }
    }

    /** Returns null for a plain 32-byte challenge (host without pairing support). */
    public static Challenge parseChallenge(byte[] payload) {
        if (payload == null || payload.length < 32 + 1 + ID_SIZE) return null;
        return new Challenge(Arrays.copyOfRange(payload, 0, 32), (payload[32] & 1) != 0,
                Arrays.copyOfRange(payload, 33, 33 + ID_SIZE));
    }

    /** AUTH_OK extension after its 16 base bytes: status(1) · hostId(16) · nameLen(1) · name. */
    public static final class AuthOkPairing {
        public final int status;
        public final byte[] hostId;
        public final String hostName;

        AuthOkPairing(int status, byte[] hostId, String hostName) {
            this.status = status;
            this.hostId = hostId;
            this.hostName = hostName;
        }
    }

    public static AuthOkPairing parseAuthOk(byte[] payload, int length) {
        int base = 16;
        if (payload == null || length < base + 1 + ID_SIZE + 1) return null;
        int status = payload[base] & 0xFF;
        byte[] hostId = Arrays.copyOfRange(payload, base + 1, base + 1 + ID_SIZE);
        int nameLen = payload[base + 1 + ID_SIZE] & 0xFF;
        int nameStart = base + 2 + ID_SIZE;
        String name = length >= nameStart + nameLen
                ? new String(payload, nameStart, nameLen, StandardCharsets.UTF_8) : "";
        return new AuthOkPairing(status, hostId, name);
    }

    public static byte[] deriveDeviceKey(String secret, byte[] nonce, byte[] deviceId, byte[] hostId) {
        return hmac(secret.getBytes(StandardCharsets.UTF_8), KEY_LABEL, nonce, deviceId, hostId);
    }

    /** HMAC-SHA256(key = deviceKey, message = nonce || "revdesk-v1"). */
    public static byte[] computeProof(byte[] deviceKey, byte[] nonce) {
        return hmac(deviceKey, nonce, AUTH_SUFFIX);
    }

    static byte[] utf8Prefix(String text, int maxBytes) {
        byte[] all = (text == null ? "" : text).getBytes(StandardCharsets.UTF_8);
        if (all.length <= maxBytes) return all;
        int end = maxBytes;
        while (end > 0 && (all[end] & 0xC0) == 0x80) end--; // don't split a UTF-8 sequence
        return Arrays.copyOf(all, end);
    }

    public static String hex(byte[] data) {
        StringBuilder sb = new StringBuilder(data.length * 2);
        for (byte b : data) sb.append(String.format("%02x", b & 0xFF));
        return sb.toString();
    }

    public static byte[] unhex(String hex) {
        if (hex == null || hex.length() % 2 != 0) return null;
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }

    private static byte[] hmac(byte[] key, byte[]... parts) {
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(key, "HmacSHA256"));
            for (byte[] part : parts) mac.update(part);
            return mac.doFinal();
        } catch (GeneralSecurityException e) {
            throw new IllegalStateException("HmacSHA256 unavailable", e);
        }
    }
}
