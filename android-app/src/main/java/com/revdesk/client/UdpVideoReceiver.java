package com.revdesk.client;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.util.Arrays;

/**
 * Receives the host's video datagrams on one ephemeral UDP port, bound once and kept across
 * reconnects so every HELLO can announce the same port, and rebuilds frames with a
 * {@link FrameReassembler}.
 *
 * <p>Hot path without allocation of our own: one pre-allocated packet buffer, and the
 * reassembled frame is lent to the callback by reference. A short socket timeout doubles as the
 * tick for dropping stalled frames and re-asking for a keyframe every 300 ms while the decoder
 * has none. Pure Java (no android.*).
 */
public final class UdpVideoReceiver {
    public interface FrameCallback {
        /** A complete frame; {@code data} is only valid during the call. */
        void onFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe);

        /** Frames were lost (or none has arrived yet): ask the host for an IDR. */
        void onKeyframeNeeded(long lastGoodSeq);
    }

    public interface AudioCallback {
        /** One self-contained AudioFrame payload; valid only during the call (must not block). */
        void onAudioPacket(byte[] data, int offset, int length);
    }

    public static final int RECEIVE_BUFFER_BYTES = 256 * 1_024;
    static final int TICK_MS = 25;
    static final long IDR_RETRY_NS = 300_000_000L;

    private final ThreadConfigurator threadConfigurator;
    private final FrameReassembler reassembler = new FrameReassembler();
    private final byte[] buffer = new byte[1_500];
    private final DatagramPacket packet = new DatagramPacket(buffer, buffer.length);

    private DatagramSocket socket;
    private Thread thread;
    private volatile boolean running;
    private volatile long sessionId;
    private volatile InetAddress expectedHost;
    private volatile FrameCallback callback;
    private volatile AudioCallback audioCallback;

    // Written by the receiver thread only, read by the UI for the HUD.
    private volatile long framesReceived;
    private volatile long bytesReceived;
    private volatile long gapCount;
    private volatile long invalidCount;
    private volatile long foreignCount;

    public UdpVideoReceiver(ThreadConfigurator threadConfigurator) {
        this.threadConfigurator = threadConfigurator == null ? ThreadConfigurator.NONE : threadConfigurator;
    }

    /** Opens the socket once; later calls return the same port. */
    public synchronized int bind() throws SocketException {
        if (socket != null && !socket.isClosed()) return socket.getLocalPort();
        DatagramSocket s = new DatagramSocket(null);
        try {
            s.setReceiveBufferSize(RECEIVE_BUFFER_BYTES);
            try {
                s.setTrafficClass(0xB8);
            } catch (SocketException ignored) {
                // a hint only
            }
            s.bind(new InetSocketAddress(0));
            s.setSoTimeout(TICK_MS);
        } catch (SocketException e) {
            s.close();
            throw e;
        }
        socket = s;
        return s.getLocalPort();
    }

    public synchronized int getLocalPort() {
        return socket == null ? -1 : socket.getLocalPort();
    }

    /** Starts receiving for a session; datagrams from other sessions or addresses are dropped. */
    public synchronized void start(long sessionId, InetAddress host, FrameCallback callback) throws SocketException {
        start(sessionId, host, callback, null);
    }

    public synchronized void start(long sessionId, InetAddress host, FrameCallback callback, AudioCallback audioCallback)
            throws SocketException {
        bind();
        setSession(sessionId, host);
        this.callback = callback;
        this.audioCallback = audioCallback;
        if (running) return;
        running = true;
        final DatagramSocket s = socket;
        thread = new Thread(new Runnable() {
            @Override
            public void run() {
                loop(s);
            }
        }, "revdesk-video-rx");
        thread.setDaemon(true);
        thread.start();
    }

    /** A new session (after a reconnect) starts from a clean reassembler. */
    public void setSession(long sessionId, InetAddress host) {
        this.expectedHost = host;
        this.sessionId = sessionId;
    }

    /** Stops the thread; the socket (and its port) stays open for the next session. */
    public synchronized void stop() {
        running = false;
        callback = null;
        audioCallback = null;
        Thread t = thread;
        thread = null;
        if (t != null) {
            try {
                t.join(500);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    public synchronized void close() {
        stop();
        if (socket != null) {
            socket.close();
            socket = null;
        }
    }

    private void loop(DatagramSocket s) {
        threadConfigurator.configure(ThreadConfigurator.VIDEO_RECEIVER);
        FrameReassembler r = reassembler;
        long activeSession = 0;
        long lastIdrRequestNs = System.nanoTime();
        while (running) {
            long session = sessionId;
            if (session != activeSession) {
                activeSession = session;
                r.reset();
                lastIdrRequestNs = System.nanoTime(); // give the host's first keyframe 300 ms
            }
            int result = FrameReassembler.NONE;
            long now;
            try {
                packet.setLength(buffer.length);
                s.receive(packet);
                now = System.nanoTime();
                if (isFromHost(packet.getAddress())) {
                    int length = packet.getLength();
                    if (Protocol.isUdpAudioPacket(buffer, length)) {
                        long audioSession = Protocol.parseUdpAudioSessionId(buffer, length);
                        if (audioSession == session) {
                            AudioCallback acb = audioCallback;
                            if (acb != null && length > Protocol.UDP_AUDIO_HEADER_SIZE) {
                                acb.onAudioPacket(buffer, Protocol.UDP_AUDIO_HEADER_SIZE, length - Protocol.UDP_AUDIO_HEADER_SIZE);
                            }
                        } else {
                            foreignCount++;
                        }
                        continue;
                    }
                    bytesReceived += length;
                    result = r.feed(buffer, length, session, now);
                } else {
                    foreignCount++;
                }
            } catch (SocketTimeoutException tick) {
                now = System.nanoTime();
            } catch (IOException e) {
                if (!running || s.isClosed()) break;
                now = System.nanoTime();
            }

            FrameCallback cb = callback;
            if (result == FrameReassembler.FRAME_READY) {
                framesReceived++;
                if (cb != null) {
                    cb.onFrame(r.frameBuffer(), 0, r.frameLength(), r.frameSeq(), r.framePtsUs(), r.frameIsKeyframe());
                }
            } else if (result == FrameReassembler.INVALID) {
                invalidCount++;
            }
            r.checkTimeout(now);
            if (r.needsIdr() || (r.isAwaitingKeyframe() && now - lastIdrRequestNs >= IDR_RETRY_NS)) {
                r.clearNeedsIdr();
                lastIdrRequestNs = now;
                if (cb != null) cb.onKeyframeNeeded(r.lastCompletedSeq());
            }
            gapCount = r.gapCount();
        }
    }

    private boolean isFromHost(InetAddress source) {
        InetAddress expected = expectedHost;
        if (expected == null || expected.equals(source)) return true; // fast path, no allocation
        return sameIPv4(expected, source);
    }

    /** An IPv4 host may appear as ::ffff:a.b.c.d on a dual-stack socket. */
    static boolean sameIPv4(InetAddress a, InetAddress b) {
        if (a == null || b == null) return false;
        byte[] x = ipv4Bytes(a.getAddress());
        byte[] y = ipv4Bytes(b.getAddress());
        return x != null && Arrays.equals(x, y);
    }

    private static byte[] ipv4Bytes(byte[] raw) {
        if (raw.length == 4) return raw;
        if (raw.length != 16) return null;
        for (int i = 0; i < 10; i++) if (raw[i] != 0) return null;
        if (raw[10] != (byte) 0xFF || raw[11] != (byte) 0xFF) return null;
        return Arrays.copyOfRange(raw, 12, 16);
    }

    public long framesReceived() {
        return framesReceived;
    }

    public long bytesReceived() {
        return bytesReceived;
    }

    public long gapCount() {
        return gapCount;
    }

    public long invalidCount() {
        return invalidCount;
    }

    public long foreignCount() {
        return foreignCount;
    }
}
