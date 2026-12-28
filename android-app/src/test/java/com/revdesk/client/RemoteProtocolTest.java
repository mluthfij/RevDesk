package com.revdesk.client;

import java.util.Arrays;

/** File and terminal messages: byte layouts must match the host's RemoteProtocolTests. */
public final class RemoteProtocolTest {
    public static void main(String[] args) throws Exception {
        byte[] request = RemoteProtocol.encodeFileRequest(7, "{\"op\":\"list\"}");
        check(request[0] == 0 && request[3] == 7 && request[4] == '{', "request id then JSON");

        byte[] response = {0, 0, 0, 9, 0, '{', '}'};
        RemoteProtocol.FileResponse r = RemoteProtocol.decodeFileResponse(response, response.length);
        check(r.requestId == 9 && !r.ok && r.json.equals("{}"), "response id, ok, JSON");
        check(RemoteProtocol.decodeStatusAllowed(new byte[] {1, '{', '}'}, 3), "status allowed");
        check(RemoteProtocol.decodeStatusJson(new byte[] {0}, 1).equals("{}"), "empty status JSON");

        byte[] chunk = RemoteProtocol.encodeChunk(5, 0x0102030405L, true, new byte[] {9, 1, 2, 3}, 1, 3);
        check(chunk.length == RemoteProtocol.CHUNK_HEADER + 3, "chunk length");
        check(Arrays.equals(Arrays.copyOf(chunk, 13), new byte[] {0, 0, 0, 5, 0, 0, 0, 1, 2, 3, 4, 5, 1}),
                "chunk header: id, offset, last");
        RemoteProtocol.Chunk parsed = new RemoteProtocol.Chunk();
        parsed.parse(chunk, chunk.length);
        check(parsed.transferId == 5 && parsed.offset == 0x0102030405L && parsed.last && parsed.dataLength == 3,
                "chunk parses back");
        boolean threw = false;
        try {
            parsed.parse(new byte[RemoteProtocol.CHUNK_HEADER + RemoteProtocol.CHUNK_DATA + 1],
                    RemoteProtocol.CHUNK_HEADER + RemoteProtocol.CHUNK_DATA + 1);
        } catch (Protocol.WireFormatException e) {
            threw = true;
        }
        check(threw, "oversized chunk is rejected");

        byte[] ack = RemoteProtocol.encodeAck(3, 1L << 33);
        long[] back = RemoteProtocol.decodeAck(ack, ack.length);
        check(back[0] == 3 && back[1] == 1L << 33, "ack round trip");
        check(RemoteProtocol.windowHasRoom(7L * RemoteProtocol.CHUNK_DATA, 0), "seven chunks out: room");
        check(!RemoteProtocol.windowHasRoom(8L * RemoteProtocol.CHUNK_DATA, 0), "eight chunks out: full");

        byte[] data = RemoteProtocol.encodeTerminalData(0x0102, new byte[] {'l', 's'}, 0, 2);
        check(Arrays.equals(data, new byte[] {1, 2, 'l', 's'}), "terminal data");
        check(RemoteProtocol.decodeTerminalId(data, data.length) == 0x0102, "terminal id");
        byte[] control = RemoteProtocol.encodeTerminalControl(1, RemoteProtocol.TERM_OPEN, 120, 40);
        check(Arrays.equals(control, new byte[] {0, 1, 1, 0, 120, 0, 40}), "terminal open bytes");
        int[] c = RemoteProtocol.decodeTerminalControl(control, control.length);
        check(c[0] == 1 && c[1] == RemoteProtocol.TERM_OPEN && c[2] == 120 && c[3] == 40, "control round trip");
        // The same bytes the host's RemoteProtocolTests expect.
        check(Arrays.equals(RemoteProtocol.encodeTerminalOpen(0, 100, 30, 0), new byte[] {0, 0, 1, 0, 100, 0, 30}),
                "open without flags is the old 7 bytes");
        check(Arrays.equals(RemoteProtocol.encodeTerminalOpen(0, 100, 30, RemoteProtocol.TERM_FLAG_KEEP_OTHERS),
                new byte[] {0, 0, 1, 0, 100, 0, 30, 1}), "open keeping the other shells");
        check(Arrays.equals(RemoteProtocol.encodeTerminalKeep(new int[] {3, 0x0102}),
                new byte[] {0, 0, 7, 0, 2, 0, 0, 0, 3, 1, 2}), "keep lists the shells");
        check(Arrays.equals(RemoteProtocol.encodeTerminalKeep(new int[0]), new byte[] {0, 0, 7, 0, 0, 0, 0}),
                "keep nothing");
        check(RemoteProtocol.isThemeColor("background", "#15191F") && RemoteProtocol.isThemeColor("color0", "#14191e")
                && RemoteProtocol.isThemeColor("color255", "#FFFFFF"), "theme colours the terminal takes");
        check(!RemoteProtocol.isThemeColor("color256", "#FFFFFF") && !RemoteProtocol.isThemeColor("color01", "#FFFFFF")
                && !RemoteProtocol.isThemeColor("selection", "#B3D7FF"), "unknown or out-of-range names are left out");
        check(!RemoteProtocol.isThemeColor("cursor", "white") && !RemoteProtocol.isThemeColor("cursor", "#FFF")
                && !RemoteProtocol.isThemeColor("cursor", null), "only #RRGGBB");
        // Every new message type gets through the frame reader (it once stopped at MSG_CAMERA_STATUS).
        for (int type = Protocol.MSG_REMOTE_STATUS; type <= Protocol.MSG_SET_VIDEO_PAUSED; type++) {
            byte[] frame = Protocol.encodeControlFrame(type, new byte[] {1, '{', '}'});
            Protocol.ControlFrameReader reader = new Protocol.ControlFrameReader(new java.io.ByteArrayInputStream(frame));
            check(reader.read() == type && reader.payloadLength() == 3, "frame reader accepts type " + type);
        }
        System.out.println("RemoteProtocolTest OK");
    }

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }
}
