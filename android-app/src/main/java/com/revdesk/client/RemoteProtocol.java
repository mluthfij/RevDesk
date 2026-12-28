package com.revdesk.client;

import java.nio.charset.StandardCharsets;

/**
 * Binary parts of the remote files / terminal messages; mirrors mac-host's RemoteProtocol.swift.
 * The JSON inside MSG_FILE_REQUEST / MSG_FILE_RESPONSE / MSG_REMOTE_STATUS is built and read with
 * org.json on the device (RemoteFiles); this class stays plain Java so the JVM tests cover it.
 */
public final class RemoteProtocol {
    private RemoteProtocol() {}

    /** Bytes per file chunk (with its 13-byte header it stays under the 64 KiB message bound). */
    public static final int CHUNK_DATA = 48 * 1024;
    public static final int CHUNK_HEADER = 13;
    public static final int CHUNK_FLAG_LAST = 1;
    /** Chunks a sender may have unacknowledged. */
    public static final int MAX_IN_FLIGHT = 8;
    public static final int TERMINAL_DATA_MAX = 32 * 1024;

    // MSG_TERMINAL_CONTROL ops.
    public static final int TERM_OPEN = 1;
    public static final int TERM_RESIZE = 2;
    public static final int TERM_CLOSE = 3;
    public static final int TERM_OPENED = 4;
    public static final int TERM_EXITED = 5;
    public static final int TERM_REFUSED = 6;
    /** Tablet: these are all the shells it holds; the Mac ends the others. */
    public static final int TERM_KEEP = 7;
    /** TERM_OPEN flag: the tablet holds several shells (windows, split panes); a new one leaves the others running. */
    public static final int TERM_FLAG_KEEP_OTHERS = 1;
    /** Most ids one TERM_KEEP may list (the Mac's limit). */
    public static final int TERM_KEEP_MAX = 256;

    /**
     * One colour of the status's "theme" (the Mac's terminal colours) that the tablet's terminal takes:
     * {@code foreground}, {@code background}, {@code cursor} or {@code color0} … {@code color255}, as
     * {@code #RRGGBB}. Anything else (a name from a newer Mac) is left out, not the whole theme.
     */
    public static boolean isThemeColor(String name, String value) {
        if (value == null || !value.matches("#[0-9A-Fa-f]{6}")) return false;
        if (name.equals("foreground") || name.equals("background") || name.equals("cursor")) return true;
        if (!name.matches("color(0|[1-9][0-9]{0,2})")) return false;
        return Integer.parseInt(name.substring(5)) < 256;
    }

    public static boolean windowHasRoom(long sent, long acked) {
        return sent - Math.min(acked, sent) < (long) MAX_IN_FLIGHT * CHUNK_DATA;
    }

    /** [requestId u32][utf-8 JSON]. */
    public static byte[] encodeFileRequest(int requestId, String json) {
        byte[] body = json.getBytes(StandardCharsets.UTF_8);
        byte[] p = new byte[4 + body.length];
        putU32(p, 0, requestId);
        System.arraycopy(body, 0, p, 4, body.length);
        return p;
    }

    /** A MSG_FILE_RESPONSE: request id, ok, and its JSON text. */
    public static final class FileResponse {
        public final int requestId;
        public final boolean ok;
        public final String json;

        FileResponse(int requestId, boolean ok, String json) {
            this.requestId = requestId;
            this.ok = ok;
            this.json = json;
        }
    }

    public static FileResponse decodeFileResponse(byte[] p, int length) throws Protocol.WireFormatException {
        require(length >= 5, "FILE_RESPONSE");
        return new FileResponse((int) getU32(p, 0), p[4] == 1, new String(p, 5, length - 5, StandardCharsets.UTF_8));
    }

    /** MSG_REMOTE_STATUS: allowed byte, then JSON text. */
    public static boolean decodeStatusAllowed(byte[] p, int length) throws Protocol.WireFormatException {
        require(length >= 1, "REMOTE_STATUS");
        return p[0] == 1;
    }

    public static String decodeStatusJson(byte[] p, int length) {
        return length > 1 ? new String(p, 1, length - 1, StandardCharsets.UTF_8) : "{}";
    }

    public static byte[] encodeChunk(int transferId, long offset, boolean last, byte[] data, int dataOffset, int count) {
        byte[] p = new byte[CHUNK_HEADER + count];
        putU32(p, 0, transferId);
        putU64(p, 4, offset);
        p[12] = (byte) (last ? CHUNK_FLAG_LAST : 0);
        System.arraycopy(data, dataOffset, p, CHUNK_HEADER, count);
        return p;
    }

    /** A received MSG_FILE_CHUNK, its data still in the reader's buffer at [CHUNK_HEADER, length). */
    public static final class Chunk {
        public int transferId;
        public long offset;
        public boolean last;
        public int dataLength;

        public void parse(byte[] p, int length) throws Protocol.WireFormatException {
            require(length >= CHUNK_HEADER && length - CHUNK_HEADER <= CHUNK_DATA, "FILE_CHUNK");
            transferId = (int) getU32(p, 0);
            offset = getU64(p, 4);
            last = (p[12] & CHUNK_FLAG_LAST) != 0;
            dataLength = length - CHUNK_HEADER;
        }
    }

    public static byte[] encodeAck(int transferId, long stored) {
        byte[] p = new byte[12];
        putU32(p, 0, transferId);
        putU64(p, 4, stored);
        return p;
    }

    /** {transferId, stored}. */
    public static long[] decodeAck(byte[] p, int length) throws Protocol.WireFormatException {
        require(length >= 12, "FILE_ACK");
        return new long[] {getU32(p, 0), getU64(p, 4)};
    }

    public static byte[] encodeTerminalData(int terminalId, byte[] data, int offset, int count) {
        byte[] p = new byte[2 + count];
        p[0] = (byte) (terminalId >> 8);
        p[1] = (byte) terminalId;
        System.arraycopy(data, offset, p, 2, count);
        return p;
    }

    public static int decodeTerminalId(byte[] p, int length) throws Protocol.WireFormatException {
        require(length >= 2, "TERMINAL");
        return ((p[0] & 0xFF) << 8) | (p[1] & 0xFF);
    }

    public static byte[] encodeTerminalControl(int terminalId, int op, int a, int b) {
        return new byte[] {
            (byte) (terminalId >> 8), (byte) terminalId, (byte) op,
            (byte) (a >> 8), (byte) a, (byte) (b >> 8), (byte) b,
        };
    }

    /** TERM_OPEN; flags travel in a trailing byte, which older Macs do not read. */
    public static byte[] encodeTerminalOpen(int terminalId, int columns, int rows, int flags) {
        byte[] p = encodeTerminalControl(terminalId, TERM_OPEN, columns, rows);
        if (flags == 0) return p;
        byte[] withFlags = java.util.Arrays.copyOf(p, p.length + 1);
        withFlags[p.length] = (byte) flags;
        return withFlags;
    }

    /** TERM_KEEP: [0 u16][op][count u16][0 u16] then each shell id the tablet holds. */
    public static byte[] encodeTerminalKeep(int[] ids) {
        int count = Math.min(ids.length, TERM_KEEP_MAX);
        byte[] p = encodeTerminalControl(0, TERM_KEEP, count, 0);
        byte[] out = java.util.Arrays.copyOf(p, p.length + count * 2);
        for (int i = 0; i < count; i++) {
            out[p.length + i * 2] = (byte) (ids[i] >> 8);
            out[p.length + i * 2 + 1] = (byte) ids[i];
        }
        return out;
    }

    /** {terminalId, op, a, b}. */
    public static int[] decodeTerminalControl(byte[] p, int length) throws Protocol.WireFormatException {
        require(length >= 7, "TERMINAL_CONTROL");
        return new int[] {
            ((p[0] & 0xFF) << 8) | (p[1] & 0xFF), p[2] & 0xFF,
            ((p[3] & 0xFF) << 8) | (p[4] & 0xFF), ((p[5] & 0xFF) << 8) | (p[6] & 0xFF),
        };
    }

    private static void require(boolean ok, String what) throws Protocol.WireFormatException {
        if (!ok) throw new Protocol.WireFormatException(Protocol.WireFormatException.TRUNCATED, what);
    }

    private static void putU32(byte[] p, int at, long v) {
        p[at] = (byte) (v >> 24);
        p[at + 1] = (byte) (v >> 16);
        p[at + 2] = (byte) (v >> 8);
        p[at + 3] = (byte) v;
    }

    private static void putU64(byte[] p, int at, long v) {
        putU32(p, at, v >>> 32);
        putU32(p, at + 4, v);
    }

    private static long getU32(byte[] p, int at) {
        return ((long) (p[at] & 0xFF) << 24) | ((p[at + 1] & 0xFF) << 16) | ((p[at + 2] & 0xFF) << 8) | (p[at + 3] & 0xFF);
    }

    private static long getU64(byte[] p, int at) {
        return (getU32(p, at) << 32) | getU32(p, at + 4);
    }
}
