package com.revdesk.client;

import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Pure JVM tests for WebSocketStream (RFC 6455 minimal client + inline Base64 for API 25).
 */
public final class WebSocketStreamTest {
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("base64 matches RFC 4648 vectors and RFC 6455 accept key", WebSocketStreamTest::base64Vectors);
        run("rejects non-loopback ws before opening socket", WebSocketStreamTest::rejectsPlainRemoteWs);
        run("handshake rejects invalid Sec-WebSocket-Accept", WebSocketStreamTest::rejectsBadAcceptKey);
        run("binary round-trip handles 7-bit, 16-bit, and 64-bit lengths", WebSocketStreamTest::binaryLengths);
        run("reassembles fragmented binary frames and auto-replies ping", WebSocketStreamTest::fragmentedAndPing);
        run("rejects text frame opcode", WebSocketStreamTest::rejectsTextFrame);
        run("rejects oversized binary frame before allocating", WebSocketStreamTest::rejectsOversizedFrame);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " websocket tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void base64Vectors() {
        assertEq(WebSocketStream.base64Encode("".getBytes(StandardCharsets.US_ASCII)), "", "empty");
        assertEq(WebSocketStream.base64Encode("f".getBytes(StandardCharsets.US_ASCII)), "Zg==", "f");
        assertEq(WebSocketStream.base64Encode("fo".getBytes(StandardCharsets.US_ASCII)), "Zm8=", "fo");
        assertEq(WebSocketStream.base64Encode("foo".getBytes(StandardCharsets.US_ASCII)), "Zm9v", "foo");
        assertEq(WebSocketStream.base64Encode("foob".getBytes(StandardCharsets.US_ASCII)), "Zm9vYg==", "foob");
        assertEq(WebSocketStream.base64Encode("fooba".getBytes(StandardCharsets.US_ASCII)), "Zm9vYmE=", "fooba");
        assertEq(WebSocketStream.base64Encode("foobar".getBytes(StandardCharsets.US_ASCII)), "Zm9vYmFy", "foobar");
        assertEq(WebSocketStream.computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ=="),
                "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "RFC 6455 sample accept key");
    }

    static void rejectsPlainRemoteWs() throws Exception {
        expectIOException(() -> WebSocketStream.connect(
                new Protocol.Endpoint("example.com", 80, "/", true, false), 1000, 1000), "ws://example.com");
        expectIOException(() -> WebSocketStream.connect(
                new Protocol.Endpoint("1.2.3.4", 47911, "/", true, false), 1000, 1000), "ws://1.2.3.4");
    }

    static void rejectsBadAcceptKey() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            Thread t = new Thread(() -> {
                try (Socket s = server.accept()) {
                    readHeaders(s.getInputStream());
                    s.getOutputStream().write(("HTTP/1.1 101 Switching Protocols\r\n"
                            + "Upgrade: websocket\r\n"
                            + "Connection: Upgrade\r\n"
                            + "Sec-WebSocket-Accept: invalid==\r\n\r\n").getBytes(StandardCharsets.US_ASCII));
                    s.getOutputStream().flush();
                } catch (IOException ignored) {
                    // test closes
                }
            });
            t.start();
            Protocol.Endpoint ep = Protocol.parseEndpoint("ws://127.0.0.1:" + server.getLocalPort(), 47911);
            expectIOException(() -> WebSocketStream.connect(ep, 2000, 2000), "bad accept key");
            t.join(2000);
        }
    }

    static void binaryLengths() throws Exception {
        int[] lengths = {1, 125, 126, 70_000};
        try (ServerSocket server = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            AtomicReference<Throwable> serverErr = new AtomicReference<>();
            Thread t = new Thread(() -> {
                try (Socket s = server.accept()) {
                    performServerHandshake(s.getInputStream(), s.getOutputStream());
                    for (int len : lengths) {
                        byte[] received = readMaskedClientFrame(s.getInputStream());
                        if (received.length != len) {
                            throw new AssertionError("server length mismatch: " + received.length + " vs " + len);
                        }
                        writeServerFrame(s.getOutputStream(), true, 0x02, received);
                    }
                } catch (Throwable err) {
                    serverErr.set(err);
                }
            });
            t.start();
            Protocol.Endpoint ep = Protocol.parseEndpoint("ws://127.0.0.1:" + server.getLocalPort() + "/ws", 47911);
            try (WebSocketStream ws = WebSocketStream.connect(ep, 2000, 2000)) {
                InputStream in = ws.getInputStream();
                OutputStream out = ws.getOutputStream();
                out.write(new byte[0]); // no-op
                for (int len : lengths) {
                    byte[] payload = patternBytes(len);
                    out.write(payload);
                    byte[] echoed = readExact(in, len);
                    check(Arrays.equals(echoed, payload), "echo mismatch for len=" + len);
                }
            }
            t.join(2000);
            if (serverErr.get() != null) throw new AssertionError("server failed", serverErr.get());
        }
    }

    static void fragmentedAndPing() throws Exception {
        byte[] part1 = patternBytes(150);
        byte[] part2 = patternBytes(200);
        byte[] pingBody = "revdesk-ping".getBytes(StandardCharsets.UTF_8);
        AtomicReference<byte[]> receivedPong = new AtomicReference<>();
        AtomicReference<Throwable> serverErr = new AtomicReference<>();

        try (ServerSocket server = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            Thread t = new Thread(() -> {
                try (Socket s = server.accept()) {
                    performServerHandshake(s.getInputStream(), s.getOutputStream());
                    OutputStream out = s.getOutputStream();
                    writeServerFrame(out, false, 0x02, part1);
                    writeServerFrame(out, true, 0x09, pingBody);
                    writeServerFrame(out, true, 0x00, part2);
                    int[] opOut = new int[1];
                    byte[] pong = readMaskedClientFrameWithOp(s.getInputStream(), opOut);
                    assertEq(opOut[0], 0x0A, "pong opcode");
                    receivedPong.set(pong);
                } catch (Throwable err) {
                    serverErr.set(err);
                }
            });
            t.start();
            Protocol.Endpoint ep = Protocol.parseEndpoint("ws://127.0.0.1:" + server.getLocalPort(), 47911);
            try (WebSocketStream ws = WebSocketStream.connect(ep, 2000, 2000)) {
                byte[] combined = readExact(ws.getInputStream(), part1.length + part2.length);
                byte[] expected = new byte[part1.length + part2.length];
                System.arraycopy(part1, 0, expected, 0, part1.length);
                System.arraycopy(part2, 0, expected, part1.length, part2.length);
                check(Arrays.equals(combined, expected), "fragmented reassembly mismatch");
            }
            t.join(2000);
            if (serverErr.get() != null) throw new AssertionError("server failed", serverErr.get());
            check(Arrays.equals(receivedPong.get(), pingBody), "auto pong echoed payload");
        }
    }

    static void rejectsTextFrame() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            Thread t = new Thread(() -> {
                try (Socket s = server.accept()) {
                    performServerHandshake(s.getInputStream(), s.getOutputStream());
                    writeServerFrame(s.getOutputStream(), true, 0x01, "hello".getBytes(StandardCharsets.UTF_8));
                } catch (IOException ignored) {
                    // closed by client
                }
            });
            t.start();
            Protocol.Endpoint ep = Protocol.parseEndpoint("ws://127.0.0.1:" + server.getLocalPort(), 47911);
            try (WebSocketStream ws = WebSocketStream.connect(ep, 2000, 2000)) {
                expectIOException(() -> ws.getInputStream().read(), "text frame rejected");
            }
            t.join(2000);
        }
    }

    static void rejectsOversizedFrame() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            Thread t = new Thread(() -> {
                try (Socket s = server.accept()) {
                    performServerHandshake(s.getInputStream(), s.getOutputStream());
                    long huge = Protocol.MAX_WS_MESSAGE_BYTES + 1L;
                    byte[] header = new byte[10];
                    header[0] = (byte) 0x82;
                    header[1] = 127;
                    for (int i = 0; i < 8; i++) header[2 + i] = (byte) (huge >>> (56 - i * 8));
                    s.getOutputStream().write(header);
                    s.getOutputStream().flush();
                } catch (IOException ignored) {
                    // closed by client
                }
            });
            t.start();
            Protocol.Endpoint ep = Protocol.parseEndpoint("ws://127.0.0.1:" + server.getLocalPort(), 47911);
            try (WebSocketStream ws = WebSocketStream.connect(ep, 2000, 2000)) {
                expectIOException(() -> ws.getInputStream().read(), "oversized frame rejected");
            }
            t.join(2000);
        }
    }

    // ---- Test RFC 6455 mini-server helpers ----

    static String performServerHandshake(InputStream in, OutputStream out) throws IOException {
        String headers = readHeaders(in);
        String key = null;
        for (String line : headers.split("\r\n")) {
            int colon = line.indexOf(':');
            if (colon > 0 && line.substring(0, colon).trim().equalsIgnoreCase("Sec-WebSocket-Key")) {
                key = line.substring(colon + 1).trim();
            }
        }
        if (key == null) throw new IOException("missing Sec-WebSocket-Key");
        String accept = WebSocketStream.computeAcceptKey(key);
        out.write(("HTTP/1.1 101 Switching Protocols\r\n"
                + "Upgrade: websocket\r\n"
                + "Connection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: " + accept + "\r\n\r\n").getBytes(StandardCharsets.US_ASCII));
        out.flush();
        return key;
    }

    static String readHeaders(InputStream in) throws IOException {
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        int match = 0;
        byte[] end = "\r\n\r\n".getBytes(StandardCharsets.US_ASCII);
        while (match < 4) {
            int b = in.read();
            if (b < 0) throw new EOFException("headers eof");
            buf.write(b);
            match = (b == end[match]) ? match + 1 : (b == '\r' ? 1 : 0);
        }
        return new String(buf.toByteArray(), StandardCharsets.US_ASCII);
    }

    static byte[] readMaskedClientFrame(InputStream in) throws IOException {
        return readMaskedClientFrameWithOp(in, new int[1]);
    }

    static byte[] readMaskedClientFrameWithOp(InputStream in, int[] opcodeOut) throws IOException {
        int b0 = in.read();
        int b1 = in.read();
        if (b0 < 0 || b1 < 0) throw new EOFException("frame eof");
        opcodeOut[0] = b0 & 0x0F;
        boolean masked = (b1 & 0x80) != 0;
        if (!masked) throw new IOException("client frame must be masked");
        long len = b1 & 0x7F;
        if (len == 126) {
            byte[] ext = readExact(in, 2);
            len = ((ext[0] & 0xFF) << 8) | (ext[1] & 0xFF);
        } else if (len == 127) {
            byte[] ext = readExact(in, 8);
            len = 0;
            for (int i = 0; i < 8; i++) len = (len << 8) | (ext[i] & 0xFF);
        }
        byte[] mask = readExact(in, 4);
        byte[] payload = readExact(in, (int) len);
        for (int i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
        return payload;
    }

    static void writeServerFrame(OutputStream out, boolean fin, int opcode, byte[] payload) throws IOException {
        out.write((fin ? 0x80 : 0x00) | (opcode & 0x0F));
        int len = payload.length;
        if (len <= 125) {
            out.write(len);
        } else if (len <= 65_535) {
            out.write(126);
            out.write((len >>> 8) & 0xFF);
            out.write(len & 0xFF);
        } else {
            out.write(127);
            long longLen = len;
            for (int i = 7; i >= 0; i--) out.write((int) ((longLen >>> (i * 8)) & 0xFF));
        }
        out.write(payload);
        out.flush();
    }

    private static byte[] readExact(InputStream in, int len) throws IOException {
        byte[] out = new byte[len];
        int off = 0;
        while (off < len) {
            int n = in.read(out, off, len - off);
            if (n < 0) throw new EOFException("eof at " + off + "/" + len);
            off += n;
        }
        return out;
    }

    private static byte[] patternBytes(int len) {
        byte[] out = new byte[len];
        for (int i = 0; i < len; i++) out[i] = (byte) ((i * 31 + 7) & 0xFF);
        return out;
    }

    interface TestBody { void run() throws Exception; }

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

    static void expectIOException(TestBody body, String label) throws Exception {
        try {
            body.run();
        } catch (IOException expected) {
            return;
        }
        throw new AssertionError("expected IOException for " + label);
    }

    private WebSocketStreamTest() {}
}
