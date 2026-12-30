package com.revdesk.client;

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
 * ControlClient + UdpVideoReceiver against a scripted fake revdesk-host on 127.0.0.1: handshake,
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
        run("tcp video is acknowledged once the host asks for it", ClientLoopbackTest::tcpVideoAcks);
        run("wrong pin is fatal and stops reconnecting", ClientLoopbackTest::badPin);
        run("busy host is retried with backoff", ClientLoopbackTest::busyRetries);
        run("reconnects after the host disappears, then disconnect sends DISCONNECT", ClientLoopbackTest::reconnectAndDisconnect);
        run("touch input: negotiated in HELLO / AUTH_OK, status updates, pointer and scroll", ClientLoopbackTest::touchInput);
        run("audio: CAP_AUDIO, SET_AUDIO, AUDIO_STATUS, TCP and UDP TA frames", ClientLoopbackTest::audioSession);
        run("mic: CAP_MIC, MIC_REQUEST, MIC_STATUS and MIC_FRAME", ClientLoopbackTest::micSession);
        run("clipboard: CAPX_CLIPBOARD after the identity, CLIPBOARD_STATUS and CLIPBOARD_DATA", ClientLoopbackTest::clipboardSession);
        run("clipboard needs remembered pairing to be declared", ClientLoopbackTest::clipboardNeedsPairing);
        run("remote mode: passphrase auth and WAN connect parameters", ClientLoopbackTest::remotePassphraseSession);
        run("websocket tunnel: passphrase enforced, full TM round-trip over RFC 6455", ClientLoopbackTest::wsTunnelSession);
        run("all-in-one routes: a dead route falls through to the next one at once", ClientLoopbackTest::multiRouteFallback);
        run("keyframe requests wait about two round trips on a slow link", ClientLoopbackTest::idrIntervalFollowsRtt);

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

        /** Runs the host side of the handshake like a host without touch support; returns HELLO. */
        byte[] handshake(int transport) throws IOException {
            return handshake(transport, -1);
        }

        /** inputState < 0 sends the original 14-byte AUTH_OK, as hosts without touch support do. */
        byte[] handshake(int transport, int inputState) throws IOException {
            return handshake(transport, inputState, -1);
        }

        byte[] handshake(int transport, int inputState, int audioState) throws IOException {
            return handshake(transport, inputState, audioState, PIN);
        }

        byte[] handshake(int transport, int inputState, int audioState, String expectedSecret) throws IOException {
            byte[] hello = expect(Protocol.MSG_HELLO);
            byte[] nonce = new byte[32];
            for (int i = 0; i < 32; i++) nonce[i] = (byte) (i * 3);
            send(Protocol.MSG_CHALLENGE, nonce);
            byte[] proof = expect(Protocol.MSG_AUTH_PROOF);
            check(Arrays.equals(proof, Protocol.computeAuthProof(expectedSecret, nonce)), "client proof is HMAC(secret, nonce)");
            byte[] ok = new byte[audioState >= 0 ? 16 : (inputState < 0 ? 14 : 15)];
            if (inputState >= 0) ok[14] = (byte) inputState;
            if (audioState >= 0) ok[15] = (byte) audioState;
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
        final BlockingQueue<byte[]> audioFrames = new LinkedBlockingQueue<>();
        volatile Protocol.AuthOk session;
        volatile InetAddress host;
        volatile byte[] lastFrame;
        volatile int fatalReason;
        volatile String fatalMessage;
        ControlClient control;

        @Override public void onStateChanged(int state, String detail) { log.add("state " + state); }

        @Override public void onAuthenticated(Protocol.AuthOk session, InetAddress hostAddress) {
            this.session = session;
            this.host = hostAddress;
            log.add("auth");
        }

        @Override public void onInputState(int inputState) { log.add("input " + inputState); }

        @Override public void onAudioStatus(int audioState) { log.add("audio " + audioState); }
        @Override public void onInputLockStatus(int lockState, int reason) { log.add("lock " + lockState + "/" + reason); }

        @Override public void onInputFeatures(int features) { log.add("features " + features); }

        @Override public void onTcpAudioFrame(byte[] data, int offset, int length) {
            audioFrames.add(Arrays.copyOfRange(data, offset, offset + length));
        }

        @Override public void onShowKeyboard() { log.add("showKeyboard"); }

        @Override public void onVideoConfig(Protocol.VideoConfig config) { log.add("config " + config.sps.length + "/" + config.pps.length); }

        @Override public void onTcpVideoFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe) {
            lastFrame = Arrays.copyOfRange(data, offset, offset + length);
            frames.add(frameSeq);
        }

        @Override public void onRtt(int rttMs) { log.add("rtt"); }

        @Override public void onFatalError(int authFailReason, String message) {
            fatalReason = authFailReason;
            fatalMessage = message;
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
            control.connect("127.0.0.1", server.getLocalPort(), PIN, udpPort, 1280, 800, 60, 2500, false, false, new Events() {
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

    static void multiRouteFallback() throws Exception {
        int deadPort;
        try (ServerSocket probe = new ServerSocket(0, 1, LOCALHOST)) {
            deadPort = probe.getLocalPort(); // closed again: connection refused, like an unplugged USB route
        }
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            java.util.List<ControlClient.Route> routes = java.util.Arrays.asList(
                    new ControlClient.Route(Protocol.parseEndpoint("127.0.0.1", deadPort), true, false),
                    new ControlClient.Route(Protocol.parseEndpoint("127.0.0.1", server.getLocalPort()), true, false));
            long started = System.nanoTime();
            control.connect(routes, PIN, 0, 1280, 800, 30, 1500, false, false, events);
            server.setSoTimeout(3_000);
            try (HostSide host = new HostSide(server.accept())) {
                check(System.nanoTime() - started < 1_500_000_000L, "second route tried without a backoff");
                host.handshake(Protocol.TRANSPORT_TCP);
                events.await("auth");
                ControlClient.Route used = control.currentRoute();
                assertEq(used.endpoint.port, server.getLocalPort(), "current route is the one that worked");
            } finally {
                control.disconnect();
            }
        }
    }

    static void tcpSession() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 30, 1500, true, false, events);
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

    static void tcpVideoAcks() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 30, 1500, true, false, events);
            try (HostSide host = new HostSide(server.accept())) {
                host.handshake(Protocol.TRANSPORT_TCP);
                events.await("auth");
                byte[] pFrame = {0, 0, 1, 0x41, 9};
                host.send(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(1, true, keyframe(500, 3)));
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 1L, "keyframe 1");
                host.send(Protocol.MSG_INPUT_FEATURES, new byte[] {(byte) Protocol.FEATURE_VIDEO_ACK});
                host.send(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(2, false, pFrame));
                assertEq(Protocol.u32(host.expect(Protocol.MSG_VIDEO_ACK), 0), 2L,
                        "the first ack is for frame 2: none before the host asked");
                host.send(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(4, false, pFrame)); // gap: held back
                assertEq(Protocol.u32(host.expect(Protocol.MSG_VIDEO_ACK), 0), 4L,
                        "a frame held back for a keyframe is still acknowledged");
            } finally {
                control.disconnect();
            }
        }
    }

    static void touchInput() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 60, 2500, true, true, events);
            try (HostSide host = new HostSide(server.accept())) {
                control.sendPointer(Protocol.POINTER_DOWN, Protocol.BUTTON_LEFT, 1, 2); // before AUTH_OK: dropped
                byte[] hello = host.handshake(Protocol.TRANSPORT_TCP, Protocol.INPUT_NEEDS_PERMISSION);
                assertEq(hello.length, 11, "HELLO carries the capabilities byte");
                assertEq(hello[10] & 0xFF, Protocol.CAP_TOUCH_INPUT | Protocol.CAP_INPUT_LOCK | Protocol.CAP_SWIPE_TRACKING
                                | Protocol.CAP_HARDWARE_KEYBOARD | Protocol.CAP_MOUSE_REL,
                        "HELLO asks for touch input and offers the input lock , swipe tracking and physical keys");
                events.await("auth");
                assertEq(events.session.inputState, Protocol.INPUT_NEEDS_PERMISSION, "AUTH_OK input state");

                host.send(Protocol.MSG_INPUT_STATUS, new byte[] {Protocol.INPUT_ACTIVE});
                events.await("input " + Protocol.INPUT_ACTIVE);
                host.send(Protocol.MSG_SHOW_KEYBOARD, new byte[0]);
                events.await("showKeyboard");

                control.sendPointer(Protocol.POINTER_DOWN, Protocol.BUTTON_RIGHT, 0x8000, 0x4000);
                byte[] pointer = host.expect(Protocol.MSG_INPUT_POINTER);
                check(Arrays.equals(pointer, Protocol.encodeInputPointer(Protocol.POINTER_DOWN, Protocol.BUTTON_RIGHT, 0x8000, 0x4000)),
                        "first pointer on the wire is the one sent after AUTH_OK");
                control.sendScroll(Protocol.SCROLL_CHANGED, -300, 1200, 0x1234, 0xABCD);
                byte[] scroll = host.expect(Protocol.MSG_INPUT_SCROLL);
                assertEq(scroll[0] & 0xFF, Protocol.SCROLL_CHANGED, "scroll phase");
                assertEq((int) (short) Protocol.u16(scroll, 1), -300, "scroll dx keeps its sign");
                assertEq(Protocol.u16(scroll, 3), 1200, "scroll dy");
                control.sendSwipe(3, Protocol.SWIPE_LEFT, 0x8000, 0x4000);
                byte[] swipe = host.expect(Protocol.MSG_INPUT_SWIPE);
                check(Arrays.equals(swipe, Protocol.encodeInputSwipe(3, Protocol.SWIPE_LEFT, 0x8000, 0x4000)),
                        "three-finger swipe payload matches wire format");
                control.sendMoveRel(-300, 1200);
                byte[] moveRel = host.expect(Protocol.MSG_INPUT_MOVE_REL);
                check(Arrays.equals(moveRel, Protocol.encodeInputMoveRel(-300, 1200)),
                        "relative cursor move payload matches wire format");
                control.sendText("halo", true);
                byte[] text = host.expect(Protocol.MSG_INPUT_TEXT);
                check(Arrays.equals(text, Protocol.encodeInputText("halo", true)),
                        "text payload matches wire format");
                control.sendKey(Protocol.KEY_RETURN);
                byte[] key = host.expect(Protocol.MSG_INPUT_KEY);
                check(Arrays.equals(key, Protocol.encodeInputKey(Protocol.KEY_RETURN)),
                        "key payload matches wire format");

                // Input lock: host offers it, tablet locks, Ctrl+C on the Mac unlocks.
                host.send(Protocol.MSG_INPUT_LOCK_STATUS, new byte[] {Protocol.LOCK_UNLOCKED, Protocol.LOCK_REASON_NONE});
                events.await("lock " + Protocol.LOCK_UNLOCKED + "/" + Protocol.LOCK_REASON_NONE);
                control.sendSetInputLock(true);
                check(Arrays.equals(host.expect(Protocol.MSG_SET_INPUT_LOCK), new byte[] {1}), "SET_INPUT_LOCK(1)");
                host.send(Protocol.MSG_INPUT_LOCK_STATUS, new byte[] {Protocol.LOCK_LOCKED, Protocol.LOCK_REASON_TABLET});
                events.await("lock " + Protocol.LOCK_LOCKED + "/" + Protocol.LOCK_REASON_TABLET);
                host.send(Protocol.MSG_INPUT_LOCK_STATUS, new byte[] {Protocol.LOCK_UNLOCKED, Protocol.LOCK_REASON_MAC_SHORTCUT});
                events.await("lock " + Protocol.LOCK_UNLOCKED + "/" + Protocol.LOCK_REASON_MAC_SHORTCUT);
                control.sendSetInputLock(false);
                check(Arrays.equals(host.expect(Protocol.MSG_SET_INPUT_LOCK), new byte[] {0}), "SET_INPUT_LOCK(0)");

                // Swipe tracking: the host says it follows swipes, then the tablet streams one.
                host.send(Protocol.MSG_INPUT_FEATURES, new byte[] {Protocol.FEATURE_SWIPE_TRACKING});
                events.await("features " + Protocol.FEATURE_SWIPE_TRACKING);
                control.sendSwipeTrack(Protocol.SWIPE_TRACK_ENDED, Protocol.SWIPE_AXIS_HORIZONTAL, -32768, 65536, 0x8000, 0x4000);
                check(Arrays.equals(host.expect(Protocol.MSG_INPUT_SWIPE_TRACK),
                        Protocol.encodeInputSwipeTrack(Protocol.SWIPE_TRACK_ENDED, Protocol.SWIPE_AXIS_HORIZONTAL, -32768, 65536, 0x8000, 0x4000)),
                        "tracked swipe payload matches wire format");
            } finally {
                control.disconnect();
            }
        }
    }

    static void audioSession() throws Exception {
        byte[] sampleAudio = ProtocolAndReassemblerTest.fromHex(ImaAdpcmDecoderTest.GOLDEN_AUDIO_FRAME_HEX);
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST); DatagramSocket hostUdp = new DatagramSocket()) {
            Events events = new Events();
            BlockingQueue<byte[]> udpAudio = new LinkedBlockingQueue<>();
            ControlClient control = new ControlClient(null);
            UdpVideoReceiver receiver = new UdpVideoReceiver(null);
            int udpPort = receiver.bind();
            control.connect("127.0.0.1", server.getLocalPort(), PIN, udpPort, 1280, 800, 60, 2500, false, true, true, new Events() {
                @Override public void onStateChanged(int state, String detail) { events.onStateChanged(state, detail); }
                @Override public void onAuthenticated(Protocol.AuthOk ok, InetAddress host) {
                    events.onAuthenticated(ok, host);
                    try {
                        receiver.start(ok.sessionId, host, events, (data, off, len) ->
                                udpAudio.add(Arrays.copyOfRange(data, off, off + len)));
                    } catch (IOException e) {
                        throw new IllegalStateException(e);
                    }
                }
                @Override public void onAudioStatus(int audioState) { events.onAudioStatus(audioState); }
                @Override public void onTcpAudioFrame(byte[] data, int offset, int length) { events.onTcpAudioFrame(data, offset, length); }
            });
            try (HostSide host = new HostSide(server.accept())) {
                byte[] hello = host.handshake(Protocol.TRANSPORT_UDP, Protocol.INPUT_ACTIVE, Protocol.AUDIO_OFF);
                assertEq(hello[10] & 0xFF,
                        Protocol.CAP_TOUCH_INPUT | Protocol.CAP_INPUT_LOCK | Protocol.CAP_SWIPE_TRACKING | Protocol.CAP_HARDWARE_KEYBOARD | Protocol.CAP_MOUSE_REL
                                | Protocol.CAP_AUDIO,
                        "HELLO declares CAP_AUDIO");
                events.await("auth");
                assertEq(events.session.audioState, Protocol.AUDIO_OFF, "AUTH_OK audioState");

                control.sendSetAudio(true);
                byte[] setOn = host.expect(Protocol.MSG_SET_AUDIO);
                check(Arrays.equals(setOn, new byte[] {1}), "SET_AUDIO(1)");
                host.send(Protocol.MSG_AUDIO_STATUS, new byte[] {Protocol.AUDIO_ACTIVE});
                events.await("audio " + Protocol.AUDIO_ACTIVE);

                byte[] datagram = new byte[Protocol.UDP_AUDIO_HEADER_SIZE + sampleAudio.length];
                datagram[0] = Protocol.UDP_AUDIO_MAGIC_0;
                datagram[1] = Protocol.UDP_AUDIO_MAGIC_1;
                datagram[2] = Protocol.VERSION;
                Protocol.putU64(datagram, 4, SID);
                System.arraycopy(sampleAudio, 0, datagram, Protocol.UDP_AUDIO_HEADER_SIZE, sampleAudio.length);
                hostUdp.send(new DatagramPacket(datagram, datagram.length, LOCALHOST, udpPort));
                byte[] gotUdp = udpAudio.poll(3, TimeUnit.SECONDS);
                check(gotUdp != null && Arrays.equals(gotUdp, sampleAudio), "UDP TA audio packet demuxed cleanly");

                host.send(Protocol.MSG_TCP_AUDIO_FRAME, sampleAudio);
                byte[] gotTcp = events.audioFrames.poll(3, TimeUnit.SECONDS);
                check(gotTcp != null && Arrays.equals(gotTcp, sampleAudio), "TCP audio frame delivered cleanly");

                control.sendSetAudio(false);
                byte[] setOff = host.expect(Protocol.MSG_SET_AUDIO);
                check(Arrays.equals(setOff, new byte[] {0}), "SET_AUDIO(0)");
            } finally {
                control.disconnect();
                receiver.close();
            }
        }
    }

    static void micSession() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            final Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.setMicSupported(true);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 0, 1280, 800, 60, 2500, true, false, false, new Events() {
                @Override public void onStateChanged(int state, String detail) { events.onStateChanged(state, detail); }
                @Override public void onAuthenticated(Protocol.AuthOk ok, InetAddress host) { events.onAuthenticated(ok, host); }
                @Override public void onMicRequest(boolean enabled) { events.log.add("mic " + enabled); }
            });
            try (HostSide host = new HostSide(server.accept())) {
                byte[] hello = host.handshake(Protocol.TRANSPORT_TCP);
                check((hello[10] & Protocol.CAP_MIC) != 0, "HELLO declares CAP_MIC");
                events.await("auth");
                host.send(Protocol.MSG_MIC_REQUEST, new byte[] {1});
                events.await("mic true");
                control.sendMicStatus(Protocol.MIC_ACTIVE);
                check(Arrays.equals(host.expect(Protocol.MSG_MIC_STATUS), new byte[] {Protocol.MIC_ACTIVE}), "MIC_STATUS(active)");
                byte[] frame = ProtocolAndReassemblerTest.fromHex(MicEncoderTest.GOLDEN_MIC_FRAME_HEX);
                control.sendMicFrame(frame);
                check(Arrays.equals(host.expect(Protocol.MSG_MIC_FRAME), frame), "MIC_FRAME delivered unchanged");
                host.send(Protocol.MSG_MIC_REQUEST, new byte[] {0});
                events.await("mic false");
            } finally {
                control.disconnect();
            }
        }
    }

    static void clipboardSession() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            final Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.setPairingKeys(new TestPairingKeys());
            control.setClipboardSupported(true);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 0, 1280, 800, 60, 2500, true, false, false, new Events() {
                @Override public void onStateChanged(int state, String detail) { events.onStateChanged(state, detail); }
                @Override public void onAuthenticated(Protocol.AuthOk ok, InetAddress host) { events.onAuthenticated(ok, host); }
                @Override public void onClipboardStatus(boolean fromTablet) { events.log.add("clipboard " + fromTablet); }
            });
            try (HostSide host = new HostSide(server.accept())) {
                byte[] hello = host.handshake(Protocol.TRANSPORT_TCP);
                check((hello[hello.length - 1] & Protocol.CAPX_CLIPBOARD) != 0, "HELLO declares CAPX_CLIPBOARD after the identity");
                events.await("auth");
                host.send(Protocol.MSG_CLIPBOARD_STATUS, new byte[] {1});
                events.await("clipboard true");
                byte[] payload = Protocol.encodeClipboardText("Copied on the tablet 👋🏽");
                check(control.sendClipboard(payload), "sendClipboard while the link is up");
                check(Arrays.equals(host.expect(Protocol.MSG_CLIPBOARD_DATA), payload), "CLIPBOARD_DATA delivered unchanged");
                host.send(Protocol.MSG_CLIPBOARD_STATUS, new byte[] {0});
                events.await("clipboard false");
            } finally {
                control.disconnect();
            }
            check(!control.sendClipboard(Protocol.encodeClipboardText("x")), "nothing takes it after disconnect");
        }
    }

    static void clipboardNeedsPairing() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            final Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.setClipboardSupported(true); // no pairing keys: no identity, so no CAPX byte either
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 0, 1280, 800, 60, 2500, true, false, false, new Events() {
                @Override public void onStateChanged(int state, String detail) { events.onStateChanged(state, detail); }
                @Override public void onAuthenticated(Protocol.AuthOk ok, InetAddress host) { events.onAuthenticated(ok, host); }
                @Override public void onClipboardStatus(boolean fromTablet) { events.log.add("clipboard " + fromTablet); }
            });
            try (HostSide host = new HostSide(server.accept())) {
                byte[] hello = host.handshake(Protocol.TRANSPORT_TCP);
                check((hello[10] & DevicePairing.CAP_PAIRING) == 0, "no pairing declared");
                assertEq(hello.length, 11, "plain HELLO, no identity and no CAPX byte");
                events.await("auth");
                check(!control.sendClipboard(Protocol.encodeClipboardText("x")), "no clipboard without the capability");
            } finally {
                control.disconnect();
            }
        }
    }

    /** Remembered pairing with no stored keys: the tablet still signs in with the PIN. */
    static final class TestPairingKeys implements ControlClient.PairingKeys {
        @Override public byte[] deviceId() { return new byte[16]; }
        @Override public String deviceName() { return "Test tablet"; }
        @Override public byte[] keyFor(byte[] hostId) { return null; }
        @Override public void onPaired(byte[] hostId, String hostName, byte[] deviceKey) {}
        @Override public void onForgotten(byte[] hostId) {}
        @Override public void onAuthenticatedWith(byte[] hostId, String hostName, int status) {}
    }

    static void remotePassphraseSession() throws Exception {
        String secret = "revdesk-lintas-negara-2026";
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), secret, 0, 1280, 800, 15, 500, true, true, true, true, events);
            try (HostSide host = new HostSide(server.accept())) {
                byte[] hello = host.handshake(Protocol.TRANSPORT_TCP, Protocol.INPUT_ACTIVE, Protocol.AUDIO_OFF, secret);
                assertEq(hello[6] & 0xFF, 15, "requested 15 fps");
                assertEq(Protocol.u16(hello, 7), 500, "requested 500 kbps");
                events.await("auth");
                check(control.isAuthenticated(), "authenticated with passphrase");
            } finally {
                control.disconnect();
            }
        }
    }

    static void badPin() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 60, 2500, false, false, events);
            try (HostSide host = new HostSide(server.accept())) {
                host.expect(Protocol.MSG_HELLO);
                host.send(Protocol.MSG_CHALLENGE, new byte[32]);
                host.expect(Protocol.MSG_AUTH_PROOF);
                host.send(Protocol.MSG_AUTH_FAIL, new byte[] {Protocol.AUTH_FAIL_BAD_PIN});
                events.await("fatal " + Protocol.AUTH_FAIL_BAD_PIN);
                check(events.fatalMessage.contains("computer"), "PIN error refers to the selected computer");
                check(!events.fatalMessage.contains("Mac"), "PIN error is not Mac-specific");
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
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 60, 2500, false, false, events);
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
            control.connect("127.0.0.1", server.getLocalPort(), PIN, 5555, 1280, 800, 60, 2500, false, false, events);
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

    static void wsTunnelSession() throws Exception {
        String passphrase = "revdesk-ws-test-2026";
        ControlClient rejected = new ControlClient(null);
        boolean threw = false;
        try {
            Protocol.Endpoint ep = Protocol.parseEndpoint("ws://127.0.0.1:47911", 443);
            rejected.connect(ep, "123456", 5555, 1280, 800, 30, 1000, false, true, false, false, new Events());
        } catch (IllegalArgumentException expected) {
            threw = true;
        }
        check(threw, "6-digit PIN rejected for WebSocket endpoint");

        try (ServerSocket server = new ServerSocket(0, 1, LOCALHOST)) {
            Protocol.Endpoint ep = Protocol.parseEndpoint("ws://127.0.0.1:" + server.getLocalPort() + "/revdesk", 443);
            Events events = new Events();
            ControlClient control = new ControlClient(null);
            control.connect(ep, passphrase, 5555, 1280, 800, 30, 1000, false, true, false, false, events);
            try (Socket s = server.accept()) {
                s.setSoTimeout(5_000);
                WebSocketStreamTest.performServerHandshake(s.getInputStream(), s.getOutputStream());
                OutputStream wsOut = s.getOutputStream();

                byte[] helloFrame = WebSocketStreamTest.readMaskedClientFrame(s.getInputStream());
                Protocol.ControlFrameReader reader = new Protocol.ControlFrameReader(
                        new java.io.ByteArrayInputStream(helloFrame));
                assertEq(reader.read(), Protocol.MSG_HELLO, "HELLO over WS");
                byte[] hello = reader.copyPayload();
                assertEq(Protocol.u16(hello, 0), 0, "udpPort forced to 0 on WS");
                assertEq(hello[9] & 0xFF, Protocol.TRANSPORT_TCP, "TCP forced on WS");

                byte[] nonce = new byte[32];
                for (int i = 0; i < 32; i++) nonce[i] = (byte) (i * 5 + 1);
                WebSocketStreamTest.writeServerFrame(wsOut, true, 0x02,
                        Protocol.encodeControlFrame(Protocol.MSG_CHALLENGE, nonce));

                byte[] proofFrame = WebSocketStreamTest.readMaskedClientFrame(s.getInputStream());
                Protocol.ControlFrameReader proofReader = new Protocol.ControlFrameReader(
                        new java.io.ByteArrayInputStream(proofFrame));
                assertEq(proofReader.read(), Protocol.MSG_AUTH_PROOF, "AUTH_PROOF over WS");
                check(Arrays.equals(proofReader.copyPayload(), Protocol.computeAuthProof(passphrase, nonce)),
                        "passphrase proof verified");

                byte[] ok = new byte[16];
                Protocol.putU64(ok, 0, SID);
                Protocol.putU16(ok, 8, 1280);
                Protocol.putU16(ok, 10, 800);
                ok[12] = 30;
                ok[13] = Protocol.TRANSPORT_TCP;
                ok[14] = Protocol.INPUT_ACTIVE;
                ok[15] = Protocol.AUDIO_UNAVAILABLE;
                WebSocketStreamTest.writeServerFrame(wsOut, true, 0x02,
                        Protocol.encodeControlFrame(Protocol.MSG_AUTH_OK, ok));
                events.await("auth");

                WebSocketStreamTest.writeServerFrame(wsOut, true, 0x02,
                        Protocol.encodeControlFrame(Protocol.MSG_VIDEO_CONFIG,
                                ProtocolAndReassemblerTest.fromHex("00046742c01f000468ce3c80")));
                events.await("config 4/4");

                byte[] key = keyframe(2_000, 3);
                WebSocketStreamTest.writeServerFrame(wsOut, true, 0x02,
                        Protocol.encodeControlFrame(Protocol.MSG_TCP_VIDEO_FRAME, tcpVideo(1, true, key)));
                assertEq(events.frames.poll(3, TimeUnit.SECONDS), 1L, "WS keyframe delivered");
                check(Arrays.equals(events.lastFrame, key), "WS keyframe bytes intact");

                control.sendPointer(Protocol.POINTER_DOWN, Protocol.BUTTON_LEFT, 100, 200);
                boolean gotPointer = false;
                boolean gotDisconnect = false;
                for (int i = 0; i < 10 && !gotPointer; i++) {
                    byte[] raw = WebSocketStreamTest.readMaskedClientFrame(s.getInputStream());
                    Protocol.ControlFrameReader r = new Protocol.ControlFrameReader(new java.io.ByteArrayInputStream(raw));
                    int t = r.read();
                    if (t == Protocol.MSG_PING) {
                        WebSocketStreamTest.writeServerFrame(wsOut, true, 0x02,
                                Protocol.encodeControlFrame(Protocol.MSG_PONG, r.copyPayload()));
                    } else if (t == Protocol.MSG_INPUT_POINTER) {
                        gotPointer = true;
                    }
                }
                check(gotPointer, "pointer arrived over WS");
                events.await("rtt");

                control.disconnect();
                for (int i = 0; i < 10 && !gotDisconnect; i++) {
                    int[] op = new int[1];
                    byte[] raw = WebSocketStreamTest.readMaskedClientFrameWithOp(s.getInputStream(), op);
                    if (op[0] == 0x08) {
                        gotDisconnect = true;
                        break;
                    }
                    if (op[0] == 0x02 && raw.length > 0) {
                        Protocol.ControlFrameReader r = new Protocol.ControlFrameReader(new java.io.ByteArrayInputStream(raw));
                        if (r.read() == Protocol.MSG_DISCONNECT) gotDisconnect = true;
                    }
                }
                check(gotDisconnect, "DISCONNECT sent over WS");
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

    static void idrIntervalFollowsRtt() {
        assertEq(ControlClient.idrIntervalNs(0), Protocol.MIN_IDR_INTERVAL_NS, "LAN keeps the 150 ms throttle");
        assertEq(ControlClient.idrIntervalNs(3_000_000L), Protocol.MIN_IDR_INTERVAL_NS, "3 ms RTT keeps 150 ms");
        assertEq(ControlClient.idrIntervalNs(800_000_000L), 1_600_000_000L, "800 ms RTT waits two round trips");
        assertEq(ControlClient.idrIntervalNs(7_000_000_000L), ControlClient.MAX_IDR_INTERVAL_NS, "capped at 3 s");
    }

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
