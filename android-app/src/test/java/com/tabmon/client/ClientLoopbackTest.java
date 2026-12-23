package com.tabmon.client;

import java.io.IOException;
import java.io.OutputStream;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/**
 * ControlClient + UdpVideoReceiver against a scripted fake tabmon-host on 127.0.0.1: handshake,
 * UDP and TCP video, keyframe recovery, heartbeat, PIN rejection and reconnect.
 */
public final class ClientLoopbackTest {
    private static final String PIN = "123456";
    private static final long SID = 0x0123456789abcdefL;
    private static final InetAddress LOCALHOST = InetAddress.getLoopbackAddress();
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("udp session: handshake, video config, frames, idr on loss, rtt", ClientLoopbackTest::udpSession);
        run("tcp fallback: frames gated until keyframe after a drop", ClientLoopbackTest::tcpSession);
        run("wrong pin is fatal and stops reconnecting", ClientLoopbackTest::badPin);
        run("busy host is retried with backoff", ClientLoopbackTest::busyRetries);
        run("reconnects after the host disappears, then disconnect sends DISCONNECT", ClientLoopbackTest::reconnectAndDisconnect);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " loopback tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    // ---- Fake host ----

    /** One accepted TCP connection, driven step by step by the test. */
    static final class HostSide implements AutoCloseable {
        final Socket socket;
        final Protocol.ControlFrameReader frames;
        final OutputStream out;
        byte[] lastPayload;

        HostSide(Socket socket) throws IOException {
            this.socket = socket;
            socket.setSoTimeout(5_000);
            socket.setTcpNoDelay(true);
            frames = new Protocol.ControlFrameReader(socket.getInputStream());
            out = socket.getOutputStream();
        }

        int read() throws IOException {
            int type = frames.read();
            lastPayload = frames.copyPayload();
            return type;
        }

        /** Reads until a frame of `type` arrives, answering pings on the way. */
        byte[] expect(int type) throws IOException {
            while (true) {
                int got = read();
                if (got == type) return lastPayload;
                if (got == Protocol.MSG_PING) send(Protocol.MSG_PONG, lastPayload);
            }
        }

        void send(int type, byte[] payload) throws IOException {
            out.write(Protocol.encodeControlFrame(type, payload));
        }

        /** Runs the host side of the handshake; returns the HELLO payload. */
        byte[] handshake(int transport) throws IOException {
            byte[] hello = expect(Protocol.MSG_HELLO);
            byte[] nonce = new byte[32];
            for (int i = 0; i < 32; i++) nonce[i] = (byte) (i * 3);
            send(Protocol.MSG_CHALLENGE, nonce);
            byte[] proof = expect(Protocol.MSG_AUTH_PROOF);
            check(Arrays.equals(proof, Protocol.computeAuthProof(PIN, nonce)), "client proof is HMAC(pin, nonce)");
            byte[] ok = new byte[14];
            Protocol.putU64(ok, 0, SID);
            Protocol.putU16(ok, 8, 1280);
            Protocol.putU16(ok, 10, 800);
            ok[12] = 60;
            ok[13] = (byte) transport;
            send(Protocol.MSG_AUTH_OK, ok);
            return hello;
        }

        @Override
        public void close() throws IOException {
            socket.close();
        }
    }

    /** Collects listener events for assertions. */
    static class Events implements ControlClient.Listener, UdpVideoReceiver.FrameCallback {
        final BlockingQueue<String> log = new LinkedBlockingQueue<>();
        final BlockingQueue<Long> frames = new LinkedBlockingQueue<>();
        final BlockingQueue<Long> idrRequests = new LinkedBlockingQueue<>();
        volatile Protocol.AuthOk session;
        volatile InetAddress host;
        volatile byte[] lastFrame;
        volatile int fatalReason;
        ControlClient control;

        @Override public void onStateChanged(int state, String detail) { log.add("state " + state); }

        @Override public void onAuthenticated(Protocol.AuthOk session, InetAddress hostAddress) {
            this.session = session;
            this.host = hostAddress;
            log.add("auth");
        }

        @Override public void onVideoConfig(Protocol.VideoConfig config) { log.add("config " + config.sps.length + "/" + config.pps.length); }

        @Override public void onTcpVideoFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe) {
            lastFrame = Arrays.copyOfRange(data, offset, offset + length);
            frames.add(frameSeq);
        }

        @Override public void onRtt(int rttMs) { log.add("rtt"); }

        @Override public void onFatalError(int authFailReason, String message) {
            fatalReason = authFailReason;
            log.add("fatal " + authFailReason);
        }

        @Override public void onFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe) {
            lastFrame = Arrays.copyOfRange(data, offset, offset + length);
            frames.add(frameSeq);
        }

        @Override public void onKeyframeNeeded(long lastGoodSeq) {
            idrRequests.add(lastGoodSeq);
            if (control != null) control.requestIdr(lastGoodSeq);
        }

        void await(String entry) throws InterruptedException {
            long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
            while (System.nanoTime() < deadline) {
                String next = log.poll(100, TimeUnit.MILLISECONDS);
                if (entry.equals(next)) return;
            }
            fail("timed out waiting for '" + entry + "'");
        }
    }

    static byte[] keyframe(int length, int seed) {
        byte[] frame = new byte[length];
        byte[] prefix = {0, 0, 0, 1, 0x67, 0x42, (byte) 0xc0, 0x1f, 0, 0, 0, 1, 0x68, (byte) 0xce, 0x3c, (byte) 0x80, 0, 0, 0, 1, 0x65};
        System.arraycopy(prefix, 0, frame, 0, prefix.length);
        for (int i = prefix.length; i < length; i++) frame[i] = (byte) (i * 13 + seed | 1);
        return frame;
    }

    static void sendUdp(DatagramSocket udp, int port, byte[] frame, long seq, boolean key) throws IOException {
        for (byte[] d : Protocol.fragment(frame, frame.length, SID, seq, seq * 16_666, key)) {
            udp.send(new DatagramPacket(d, d.length, LOCALHOST, port));
        }
    }

    static byte[] tcpVideo(long seq, boolean key, byte[] frame) {
        byte[] payload = new byte[Protocol.TCP_VIDEO_HEADER_SIZE + frame.length];
        Protocol.putU32(payload, 0, seq);
        payload[4] = (byte) (key ? Protocol.FLAG_KEYFRAME | Protocol.FLAG_END_OF_FRAME : Protocol.FLAG_END_OF_FRAME);
        Protocol.putU64(payload, 5, seq * 16_666);
        System.arraycopy(frame, 0, payload, Protocol.TCP_VIDEO_HEADER_SIZE, frame.length);
        return payload;
    }

    // ---- Tests ----

    static void udpSession() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST); DatagramSocket hostUdp = new DatagramSocket()) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            UdpVideoReceiver receiver = new UdpVideoReceiver(null);
            events.control = control;
            int udpPort = receiver.bind();
            control.connect("127.0.0.1", server.getLocalPort(), PIN, udpPort, 1280, 800, 60, 2500, false, new Events() {
                // Forward control events to `events`, starting the receiver on AUTH_OK like MainActivity does.
                @Override public void onStateChanged(int state, String detail) { events.onStateChanged(state, detail); }
                @Override public void onAuthenticated(Protocol.AuthOk ok, InetAddress host) {
                    events.onAuthenticated(ok, host);
                    try {
                        receiver.start(ok.sessionId, host, events);
                    } catch (IOException e) {
                        throw new IllegalStateException(e);
                    }
                }
                @Override public void onVideoConfig(Protocol.VideoConfig config) { events.onVideoConfig(config); }
                @Override public void onRtt(int rttMs) { events.onRtt(rttMs); }
            });
            try (HostSide host = new HostSide(server.accept())) {
                byte[] hello = host.handshake(Protocol.TRANSPORT_UDP);
                assertEq(Protocol.u16(hello, 0), udpPort, "HELLO carries the receiver's port");
                assertEq(hello[9] & 0xFF, Protocol.TRANSPORT_UDP, "HELLO asks for UDP");
                events.await("auth");
                assertEq(events.session.sessionId, SID, "sessionId");
                host.send(Protocol.MSG_VIDEO_CONFIG, ProtocolAndReassemblerTest.fromHex("00046742c01f000468ce3c80"));
                events.await("config 4/4");

                byte[] key = keyframe(3_000, 1);
                sendUdp(hostUdp, udpPort, key, 10, true);
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 10L, "keyframe 10 delivered");
                check(Arrays.equals(events.lastFrame, key), "keyframe bytes intact");
                sendUdp(hostUdp, udpPort, new byte[] {0, 0, 0, 1, 0x41, 1, 2, 3}, 11, false);
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 11L, "P-frame 11 delivered");

                events.idrRequests.clear();
                sendUdp(hostUdp, udpPort, new byte[] {0, 0, 0, 1, 0x41, 4, 5, 6}, 13, false); // 12 lost
                assertEq(events.idrRequests.poll(3, TimeUnit.SECONDS), 11L, "loss asks for IDR after frame 11");
                byte[] idr = host.expect(Protocol.MSG_REQUEST_IDR);
                assertEq(Protocol.u32(idr, 0), 11L, "REQUEST_IDR reaches the host with lastGoodSeq");
                check(events.frames.poll(200, TimeUnit.MILLISECONDS) == null, "frame after the gap not delivered");
                sendUdp(hostUdp, udpPort, keyframe(2_000, 2), 14, true);
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 14L, "keyframe 14 recovers");

                host.expect(Protocol.MSG_PING); // client pings every second ...
                host.send(Protocol.MSG_PONG, host.lastPayload);
                events.await("rtt"); // ... and measures the round trip
            } finally {
                control.disconnect();
                receiver.close();
            }
        }
    }

    static void tcpSession() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 30, 1500, true, events);
            try (HostSide host = new HostSide(server.accept())) {
                byte[] hello = host.handshake(Protocol.TRANSPORT_TCP);
                assertEq(Protocol.u16(hello, 0), 0, "TCP mode announces no UDP port");
                assertEq(hello[9] & 0xFF, Protocol.TRANSPORT_TCP, "HELLO asks for TCP");
                assertEq(hello[6] & 0xFF, 30, "requested fps");
                events.await("auth");

                byte[] key = keyframe(70_000, 3); // larger than one control message may be
                host.send(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(1, true, key));
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 1L, "keyframe 1");
                check(Arrays.equals(events.lastFrame, key), "70 KB keyframe intact");
                host.send(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(2, false, new byte[] {0, 0, 1, 0x41, 9}));
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 2L, "P-frame 2");
                host.send(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(4, false, new byte[] {0, 0, 1, 0x41, 9})); // host dropped 3
                byte[] idr = host.expect(Protocol.MSG_REQUEST_IDR);
                assertEq(Protocol.u32(idr, 0), 2L, "gap asks for IDR after frame 2");
                check(events.frames.poll(200, TimeUnit.MILLISECONDS) == null, "P-frame 4 held back");
                host.send(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(5, true, keyframe(500, 4)));
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 5L, "keyframe 5 resumes video");

                control.updateParams(30, 4000);
                byte[] params = host.expect(Protocol.MSG_UPDATE_PARAMS);
                assertEq(params[0] & 0xFF, 30, "fps");
                assertEq(Protocol.u16(params, 1), 4000, "bitrate");
            } finally {
                control.disconnect();
            }
        }
    }

    static void badPin() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 60, 2500, false, events);
            try (HostSide host = new HostSide(server.accept())) {
                host.expect(Protocol.MSG_HELLO);
                host.send(Protocol.MSG_CHALLENGE, new byte[32]);
                host.expect(Protocol.MSG_AUTH_PROOF);
                host.send(Protocol.MSG_AUTH_FAIL, new byte[] {Protocol.AUTH_FAIL_BAD_PIN});
                events.await("fatal " + Protocol.AUTH_FAIL_BAD_PIN);
                server.setSoTimeout(1_500);
                try {
                    server.accept().close();
                    fail("client reconnected after a wrong PIN");
                } catch (java.net.SocketTimeoutException expected) {
                    // no second attempt
                }
            } finally {
                control.disconnect();
            }
        }
    }

    static void busyRetries() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 60, 2500, false, events);
            try {
                try (HostSide host = new HostSide(server.accept())) {
                    host.expect(Protocol.MSG_HELLO);
                    host.send(Protocol.MSG_AUTH_FAIL, new byte[] {Protocol.AUTH_FAIL_BUSY});
                }
                long start = System.nanoTime();
                server.setSoTimeout(3_000);
                try (HostSide again = new HostSide(server.accept())) {
                    long waitedMs = (System.nanoTime() - start) / 1_000_000;
                    check(waitedMs >= 800, "waited about 1 s before retrying (" + waitedMs + " ms)");
                    again.handshake(Protocol.TRANSPORT_UDP);
                    events.await("auth");
                }
            } finally {
                control.disconnect();
            }
        }
    }

    static void reconnectAndDisconnect() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 60, 2500, false, events);
            try {
                try (HostSide host = new HostSide(server.accept())) {
                    host.handshake(Protocol.TRANSPORT_UDP);
                    events.await("auth");
                    host.send(Protocol.MSG_DISCONNECT, null); // host quits
                }
                events.await("state " + ControlClient.STATE_RECONNECTING);
                server.setSoTimeout(3_000);
                try (HostSide host = new HostSide(server.accept())) {
                    host.handshake(Protocol.TRANSPORT_UDP);
                    events.await("auth");
                    control.disconnect();
                    host.expect(Protocol.MSG_DISCONNECT);
                    check(!control.isAuthenticated(), "client stopped");
                }
            } finally {
                control.disconnect();
            }
        }
    }

    // ---- Mini framework ----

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

    static void fail(String message) { throw new AssertionError(message); }

    static void check(boolean condition, String message) {
        if (!condition) fail(message);
    }

    static void assertEq(Object actual, Object expected, String message) {
        if (actual == null ? expected != null : !actual.equals(expected)) {
            fail(message + ": expected <" + expected + "> but was <" + actual + ">");
        }
    }

    private ClientLoopbackTest() {}
}
