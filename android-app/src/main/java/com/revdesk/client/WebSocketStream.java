package com.revdesk.client;

import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.security.SecureRandom;
import javax.net.ssl.HostnameVerifier;
import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLParameters;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SSLSocketFactory;

/**
 * Minimal pure-Java RFC 6455 WebSocket client (zero external dependencies, API 23+ compatible).
 *
 * <p>Exposes standard {@link InputStream}/{@link OutputStream} views over binary WebSocket frames
 * so {@link ControlClient} and {@link Protocol.ControlFrameReader} work identically over TCP or
 * Cloudflare Tunnel ({@code wss://}). Plain {@code ws://} is restricted strictly to loopback.
 */
public final class WebSocketStream implements Closeable {
    private static final String WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    private static final int MAX_HEADER_BYTES = 16 * 1_024;
    private static final int MAX_CONTROL_BYTES = 125;
    private static final char[] BASE64 =
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".toCharArray();

    private static final int OP_CONT = 0x00;
    private static final int OP_TEXT = 0x01;
    private static final int OP_BINARY = 0x02;
    private static final int OP_CLOSE = 0x08;
    private static final int OP_PING = 0x09;
    private static final int OP_PONG = 0x0A;

    private final Socket socket;
    private final OutputStream rawOut;
    private final Object writeLock = new Object();
    private final SecureRandom rng = new SecureRandom();
    private final WsInputStream in;
    private final WsOutputStream out;
    private volatile boolean closed;

    private WebSocketStream(Socket socket, InputStream rawIn, OutputStream rawOut) {
        this.socket = socket;
        this.rawOut = rawOut;
        this.in = new WsInputStream(rawIn);
        this.out = new WsOutputStream();
    }

    public static WebSocketStream connect(Protocol.Endpoint endpoint, int connectTimeoutMs, int readTimeoutMs)
            throws IOException {
        if (endpoint == null || !endpoint.useWebSocket) {
            throw new IOException("Endpoint is not a WebSocket URL");
        }
        if (!endpoint.secure && !Protocol.isLoopbackHost(endpoint.host)) {
            throw new IOException("Unencrypted ws:// is allowed only on loopback addresses");
        }

        Socket socket = null;
        try {
            socket = endpoint.secure ? openTlsSocket(endpoint, connectTimeoutMs, readTimeoutMs)
                    : openLoopbackSocket(endpoint, connectTimeoutMs, readTimeoutMs);
            InputStream rawIn = socket.getInputStream();
            OutputStream rawOut = socket.getOutputStream();
            performHandshake(endpoint, rawIn, rawOut);
            // The short read tick only applies once the tunnel is up: TLS and the HTTP upgrade through
            // Cloudflare routinely take longer than one tick, which made every first attempt time out.
            socket.setSoTimeout(readTimeoutMs);
            return new WebSocketStream(socket, rawIn, rawOut);
        } catch (IOException e) {
            if (socket != null) {
                try {
                    socket.close();
                } catch (IOException ignored) {
                    // best effort cleanup
                }
            }
            throw e;
        }
    }

    private static int handshakeTimeout(int connectTimeoutMs, int readTimeoutMs) {
        return Math.max(connectTimeoutMs, readTimeoutMs);
    }

    private static Socket openLoopbackSocket(Protocol.Endpoint endpoint, int connectTimeoutMs, int readTimeoutMs)
            throws IOException {
        Socket socket = new Socket();
        try {
            socket.setTcpNoDelay(true);
            socket.connect(new InetSocketAddress(endpoint.host, endpoint.port), connectTimeoutMs);
            socket.setSoTimeout(handshakeTimeout(connectTimeoutMs, readTimeoutMs));
            return socket;
        } catch (IOException | RuntimeException e) {
            closeQuietly(socket);
            throw e;
        }
    }

    private static Socket openTlsSocket(Protocol.Endpoint endpoint, int connectTimeoutMs, int readTimeoutMs)
            throws IOException {
        Socket tcp = new Socket();
        SSLSocket ssl = null;
        try {
            tcp.setTcpNoDelay(true);
            tcp.connect(new InetSocketAddress(endpoint.host, endpoint.port), connectTimeoutMs);
            tcp.setSoTimeout(handshakeTimeout(connectTimeoutMs, readTimeoutMs));

            SSLSocketFactory factory = (SSLSocketFactory) SSLSocketFactory.getDefault();
            ssl = (SSLSocket) factory.createSocket(tcp, endpoint.host, endpoint.port, true);
            ssl.setTcpNoDelay(true);
            ssl.setSoTimeout(handshakeTimeout(connectTimeoutMs, readTimeoutMs));
            try {
                SSLParameters params = ssl.getSSLParameters();
                params.setEndpointIdentificationAlgorithm("HTTPS");
                ssl.setSSLParameters(params);
            } catch (NoSuchMethodError ignored) {
                // API 23 fallback: verified below via HostnameVerifier
            }
            ssl.startHandshake();
            HostnameVerifier verifier = HttpsURLConnection.getDefaultHostnameVerifier();
            if (!verifier.verify(endpoint.host, ssl.getSession())) {
                throw new IOException("The TLS certificate does not match the host " + endpoint.host);
            }
            return ssl;
        } catch (IOException | RuntimeException e) {
            closeQuietly(ssl != null ? ssl : tcp);
            throw e;
        }
    }

    private static void closeQuietly(Socket socket) {
        try {
            socket.close();
        } catch (IOException ignored) {
            // best effort cleanup
        }
    }

    private static void performHandshake(Protocol.Endpoint endpoint, InputStream rawIn, OutputStream rawOut)
            throws IOException {
        byte[] nonce = new byte[16];
        new SecureRandom().nextBytes(nonce);
        String key = base64Encode(nonce);
        String expectedAccept = computeAcceptKey(key);

        int defaultPort = endpoint.secure ? 443 : 80;
        String hostLiteral = endpoint.host.indexOf(':') >= 0 ? "[" + endpoint.host + "]" : endpoint.host;
        String hostHeader = endpoint.port == defaultPort ? hostLiteral : hostLiteral + ":" + endpoint.port;

        String request = "GET " + endpoint.path + " HTTP/1.1\r\n"
                + "Host: " + hostHeader + "\r\n"
                + "Upgrade: websocket\r\n"
                + "Connection: Upgrade\r\n"
                + "Sec-WebSocket-Key: " + key + "\r\n"
                + "Sec-WebSocket-Version: 13\r\n\r\n";
        rawOut.write(request.getBytes(StandardCharsets.US_ASCII));
        rawOut.flush();

        String response = readHttpHeaders(rawIn);
        String[] lines = response.split("\r\n");
        if (lines.length == 0 || !lines[0].contains(" 101")) {
            throw new IOException("WebSocket upgrade rejected: " + (lines.length > 0 ? lines[0] : "empty"));
        }
        String accept = null;
        for (int i = 1; i < lines.length; i++) {
            int colon = lines[i].indexOf(':');
            if (colon > 0 && lines[i].substring(0, colon).trim().equalsIgnoreCase("Sec-WebSocket-Accept")) {
                accept = lines[i].substring(colon + 1).trim();
            }
        }
        if (!expectedAccept.equals(accept)) {
            throw new IOException("Invalid Sec-WebSocket-Accept");
        }
    }

    private static String readHttpHeaders(InputStream in) throws IOException {
        ByteArrayOutputStream buf = new ByteArrayOutputStream(256);
        int matched = 0;
        final byte[] terminator = {'\r', '\n', '\r', '\n'};
        while (matched < 4) {
            if (buf.size() >= MAX_HEADER_BYTES) {
                throw new IOException("WebSocket HTTP headers are too large");
            }
            int b = in.read();
            if (b < 0) throw new EOFException("Connection lost during the WebSocket handshake");
            buf.write(b);
            if (b == terminator[matched]) {
                matched++;
            } else {
                matched = b == '\r' ? 1 : 0;
            }
        }
        return new String(buf.toByteArray(), StandardCharsets.US_ASCII);
    }

    public InputStream getInputStream() {
        return in;
    }

    public OutputStream getOutputStream() {
        return out;
    }

    public void setSoTimeout(int timeoutMs) throws IOException {
        socket.setSoTimeout(timeoutMs);
    }

    @Override
    public void close() throws IOException {
        if (closed) return;
        closed = true;
        synchronized (writeLock) {
            try {
                writeClientFrame(rawOut, OP_CLOSE, new byte[0], 0, 0, rng);
            } catch (IOException ignored) {
                // closing anyway
            }
        }
        socket.close();
    }

    private void sendControlFrame(int opcode, byte[] payload, int length) throws IOException {
        if (closed) return;
        synchronized (writeLock) {
            writeClientFrame(rawOut, opcode, payload, 0, length, rng);
        }
    }

    /** Writes one RFC 6455 masked client frame without allocating a second copy of large payloads. */
    static void writeClientFrame(OutputStream out, int opcode, byte[] payload, int offset, int length, SecureRandom rng)
            throws IOException {
        out.write(0x80 | (opcode & 0x0F));
        if (length <= 125) {
            out.write(0x80 | length);
        } else if (length <= 65_535) {
            out.write(0x80 | 126);
            out.write((length >>> 8) & 0xFF);
            out.write(length & 0xFF);
        } else {
            out.write(0x80 | 127);
            long len = length;
            for (int i = 7; i >= 0; i--) {
                out.write((int) ((len >>> (i * 8)) & 0xFF));
            }
        }
        byte[] mask = new byte[4];
        rng.nextBytes(mask);
        out.write(mask);

        byte[] chunk = new byte[Math.min(Math.max(length, 1), 4_096)];
        int pos = 0;
        while (pos < length) {
            int n = Math.min(chunk.length, length - pos);
            for (int i = 0; i < n; i++) {
                chunk[i] = (byte) (payload[offset + pos + i] ^ mask[(pos + i) & 3]);
            }
            out.write(chunk, 0, n);
            pos += n;
        }
        out.flush();
    }

    static String computeAcceptKey(String clientKey) {
        try {
            MessageDigest sha1 = MessageDigest.getInstance("SHA-1");
            sha1.update((clientKey + WS_GUID).getBytes(StandardCharsets.US_ASCII));
            return base64Encode(sha1.digest());
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("SHA-1 unavailable", e);
        }
    }

    /** RFC 4648 Base64 encoder for JVM 8 and Android API 23-25 (where java.util.Base64 is absent). */
    static String base64Encode(byte[] input) {
        if (input.length == 0) return "";
        StringBuilder sb = new StringBuilder(((input.length + 2) / 3) * 4);
        int i = 0;
        while (i < input.length) {
            int b0 = input[i++] & 0xFF;
            int b1 = i < input.length ? input[i++] & 0xFF : -1;
            int b2 = i < input.length ? input[i++] & 0xFF : -1;
            sb.append(BASE64[b0 >>> 2]);
            sb.append(BASE64[((b0 & 0x03) << 4) | (b1 >= 0 ? (b1 >>> 4) : 0)]);
            sb.append(b1 >= 0 ? BASE64[((b1 & 0x0F) << 2) | (b2 >= 0 ? (b2 >>> 6) : 0)] : '=');
            sb.append(b2 >= 0 ? BASE64[b2 & 0x3F] : '=');
        }
        return sb.toString();
    }

    private final class WsOutputStream extends OutputStream {
        private final byte[] single = new byte[1];

        @Override
        public void write(int b) throws IOException {
            single[0] = (byte) b;
            write(single, 0, 1);
        }

        @Override
        public void write(byte[] b, int off, int len) throws IOException {
            if (len == 0) return;
            if (closed) throw new IOException("WebSocket is closed");
            synchronized (writeLock) {
                writeClientFrame(rawOut, OP_BINARY, b, off, len, rng);
            }
        }
    }

    /** Streaming frame decoder that preserves SocketTimeoutException cleanly across any byte boundary. */
    private final class WsInputStream extends InputStream {
        private final InputStream rawIn;
        private final byte[] single = new byte[1];

        // Header parsing state (resumable across SocketTimeoutException).
        private final byte[] headerBuf = new byte[10];
        private int headerPos;
        private int headerTarget = 2;
        private boolean headerBaseDone;

        // Current frame state.
        private boolean inControl;
        private int controlOp;
        private final byte[] controlBuf = new byte[MAX_CONTROL_BYTES];
        private int controlPos;
        private int controlLen;

        private boolean inData;
        private boolean dataFin;
        private int dataRemaining;
        private boolean messageOpen;
        private int messageBytes;
        private boolean eof;

        WsInputStream(InputStream rawIn) {
            this.rawIn = rawIn;
        }

        @Override
        public int read() throws IOException {
            int n = read(single, 0, 1);
            return n < 0 ? -1 : (single[0] & 0xFF);
        }

        @Override
        public int read(byte[] dst, int off, int len) throws IOException {
            if (len == 0) return 0;
            while (true) {
                if (eof || closed) return -1;
                if (inData) {
                    if (dataRemaining == 0) {
                        inData = false;
                        if (dataFin) {
                            messageOpen = false;
                            messageBytes = 0;
                        }
                        continue;
                    }
                    int want = Math.min(len, dataRemaining);
                    int n = rawIn.read(dst, off, want);
                    if (n < 0) {
                        eof = true;
                        throw new EOFException("WebSocket connection lost mid-frame");
                    }
                    dataRemaining -= n;
                    return n;
                }
                if (inControl) {
                    while (controlPos < controlLen) {
                        int n = rawIn.read(controlBuf, controlPos, controlLen - controlPos);
                        if (n < 0) {
                            eof = true;
                            throw new EOFException("WebSocket connection lost mid-control frame");
                        }
                        controlPos += n;
                    }
                    inControl = false;
                    if (controlOp == OP_CLOSE) {
                        eof = true;
                        return -1;
                    }
                    if (controlOp == OP_PING) {
                        sendControlFrame(OP_PONG, controlBuf, controlLen);
                    }
                    continue;
                }
                if (!readHeader()) {
                    eof = true;
                    return -1;
                }
            }
        }

        private boolean readHeader() throws IOException {
            while (headerPos < headerTarget) {
                int n = rawIn.read(headerBuf, headerPos, headerTarget - headerPos);
                if (n < 0) {
                    if (headerPos == 0 && !messageOpen) return false;
                    throw new EOFException("WebSocket connection lost while reading the header");
                }
                headerPos += n;
                if (!headerBaseDone && headerPos >= 2) {
                    headerBaseDone = true;
                    int lenCode = headerBuf[1] & 0x7F;
                    if ((headerBuf[1] & 0x80) != 0) {
                        throw new IOException("Server WebSocket frames must be unmasked");
                    }
                    if ((headerBuf[0] & 0x70) != 0) {
                        throw new IOException("WebSocket RSV bits are not supported");
                    }
                    if (lenCode == 126) headerTarget = 4;
                    else if (lenCode == 127) headerTarget = 10;
                    else headerTarget = 2;
                }
            }

            int b0 = headerBuf[0] & 0xFF;
            int b1 = headerBuf[1] & 0xFF;
            boolean fin = (b0 & 0x80) != 0;
            int opcode = b0 & 0x0F;
            int lenCode = b1 & 0x7F;
            long payloadLen;
            if (lenCode <= 125) {
                payloadLen = lenCode;
            } else if (lenCode == 126) {
                payloadLen = ((headerBuf[2] & 0xFF) << 8) | (headerBuf[3] & 0xFF);
            } else {
                payloadLen = 0;
                for (int i = 2; i < 10; i++) {
                    payloadLen = (payloadLen << 8) | (headerBuf[i] & 0xFF);
                }
                if (payloadLen < 0) throw new IOException("Invalid WebSocket frame length");
            }

            // Reset header state for the next frame before dispatching.
            headerPos = 0;
            headerTarget = 2;
            headerBaseDone = false;

            if (opcode >= 0x08) {
                if (!fin || payloadLen > MAX_CONTROL_BYTES) {
                    throw new IOException("Invalid WebSocket control frame");
                }
                inControl = true;
                controlOp = opcode;
                controlPos = 0;
                controlLen = (int) payloadLen;
                return true;
            }
            if (opcode == OP_TEXT) {
                throw new IOException("WebSocket text frames are not supported");
            }
            if (opcode == OP_BINARY) {
                if (messageOpen) throw new IOException("A new WebSocket binary frame arrived before the previous message ended");
                if (payloadLen > Protocol.MAX_WS_MESSAGE_BYTES) {
                    throw new IOException("WebSocket message exceeds the 2 MB limit");
                }
                messageOpen = !fin;
                messageBytes = (int) payloadLen;
            } else if (opcode == OP_CONT) {
                if (!messageOpen) throw new IOException("Continuation frame without an initial message");
                if (payloadLen > Protocol.MAX_WS_MESSAGE_BYTES - messageBytes) {
                    throw new IOException("Fragmented WebSocket message exceeds the 2 MB limit");
                }
                messageBytes += (int) payloadLen;
            } else {
                throw new IOException("Unknown WebSocket opcode: " + opcode);
            }

            dataFin = fin;
            dataRemaining = (int) payloadLen;
            inData = true;
            return true;
        }
    }
}
