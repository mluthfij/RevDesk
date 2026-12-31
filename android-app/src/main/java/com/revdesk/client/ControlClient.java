package com.revdesk.client;

import java.io.Closeable;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.ConnectException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NoRouteToHostException;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * TCP control channel to revdesk-host: HELLO → CHALLENGE → AUTH_PROOF → AUTH_OK, then a PING
 * every second, IDR and parameter requests, and (TCP fallback) whole video frames.
 *
 * <p>Reconnects by itself with a 1 s → 2 s → 4 s backoff, except when the host rejects the PIN
 * or the protocol version: those end the connection for good ({@link Listener#onFatalError}).
 * Pure Java (no android.*). Listener calls arrive on the client's reader thread; nothing is
 * written to the socket from the caller's thread, so every public method is safe on Android's
 * main thread.
 */
public final class ControlClient {
    public static final int STATE_CONNECTING = 1;
    public static final int STATE_AUTHENTICATING = 2;
    public static final int STATE_CONNECTED = 3;
    public static final int STATE_RECONNECTING = 4;
    public static final int STATE_STOPPED = 5;

    public interface Listener {
        void onStateChanged(int state, String detail);

        /** After every successful (re)authentication, before any video of that session. */
        void onAuthenticated(Protocol.AuthOk session, InetAddress hostAddress);

        /** The host's touch input state changed mid-session (e.g. Accessibility was granted). */
        void onInputState(int inputState);

        /** The host's audio streaming state changed. */
        default void onAudioStatus(int audioState) {}

        /** TCP fallback audio frame; {@code data} is valid only during the call. */
        default void onTcpAudioFrame(byte[] data, int offset, int length) {}

        /** The host detected a focused text input after a tablet click. */
        default void onShowKeyboard() {}

        /** The Mac's own keyboard / trackpad lock changed (Protocol.LOCK_* state and LOCK_REASON_*). */
        default void onInputLockStatus(int lockState, int reason) {}

        /** What the host understands beyond v1 touch input (Protocol.FEATURE_* bits). */
        default void onInputFeatures(int features) {}

        /** The Mac wants (or no longer wants) this tablet's microphone. Only with setMicSupported(true). */
        default void onMicRequest(boolean enabled) {}

        /** The Mac wants (or no longer wants) this tablet's camera. Only with setCameraSupported(true). */
        default void onCameraRequest(Protocol.CameraRequest request) {}

        /**
         * File / terminal traffic (MSG_REMOTE_STATUS … MSG_TERMINAL_CONTROL), on the reader thread.
         * {@code payload} is the reader's buffer: use or copy it before returning.
         */
        default void onRemoteMessage(int type, byte[] payload, int length) {}

        /**
         * Whether the Mac puts what the tablet copies on its clipboard (its "Tablet clipboard to Mac"
         * switch), on the reader thread. Sent once per session and again on every change; never by a
         * host that predates it. Only with setClipboardSupported(true).
         */
        default void onClipboardStatus(boolean fromTablet) {}

        /**
         * Live reachable routes (USB/LAN/VPN/WSS) advertised by the host, on the reader thread.
         * Only with setHostRoutesSupported(true).
         */
        default void onHostRoutes(List<Protocol.HostRoute> routes) {}

        void onVideoConfig(Protocol.VideoConfig config);

        /**
         * TCP fallback frame, already filtered so it is decodable (after a host-side drop,
         * P-frames are held back until the next keyframe). {@code data} is valid only during
         * the call.
         */
        void onTcpVideoFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe);

        void onRtt(int rttMs);

        /** Wrong PIN, protocol mismatch or rate limit: the client has stopped. */
        void onFatalError(int authFailReason, String message);
    }

    static final int CONNECT_TIMEOUT_MS = 5_000;
    static final int REMOTE_CONNECT_TIMEOUT_MS = 10_000;
    static final int MULTI_ROUTE_CONNECT_TIMEOUT_MS = 2_500;
    static final int MULTI_ROUTE_VPN_CONNECT_TIMEOUT_MS = 4_000;
    static final long HANDSHAKE_TIMEOUT_NS = 5_000_000_000L;
    static final long REMOTE_HANDSHAKE_TIMEOUT_NS = 20_000_000_000L;
    static final int READ_TICK_MS = 250;
    /**
     * Matches the host: no inbound byte for this long means the link is dead. Busy public Wi-Fi
     * often goes silent for several seconds and then recovers; waiting it out keeps the session
     * (and keys typed meanwhile, held by TCP) instead of dropping them in a reconnect.
     */
    static final long DEAD_AFTER_NS = 8_000_000_000L;
    static final long REMOTE_DEAD_AFTER_NS = 12_000_000_000L;
    /** A keyframe request waits at most this long for the previous one, however slow the link. */
    static final long MAX_IDR_INTERVAL_NS = 3_000_000_000L;
    static final long PING_INTERVAL_MS = 1_000;
    static final long REMOTE_PING_INTERVAL_MS = 2_000;
    static final long[] BACKOFF_MS = {1_000, 2_000, 4_000};
    static final long[] REMOTE_BACKOFF_MS = {1_000, 2_000, 4_000, 8_000};

    /**
     * The keyframe asked for cannot arrive sooner than a round trip. On a slow link asking again every
     * 150 ms only makes the host send more large keyframes, which slows the link further.
     */
    static long idrIntervalNs(long rttNs) {
        return Math.min(MAX_IDR_INTERVAL_NS, Math.max(Protocol.MIN_IDR_INTERVAL_NS, 2 * rttNs));
    }

    private final ThreadConfigurator threadConfigurator;
    private volatile Connection current;
    private volatile PairingKeys pairingKeys;
    private volatile boolean micSupported;
    private volatile boolean cameraSupported;
    private volatile boolean remoteAccessSupported;
    private volatile boolean clipboardSupported;
    private volatile boolean hostRoutesSupported;
    private static final int MAX_QUEUED_CAMERA_FRAMES = 4;
    private static final int MAX_QUEUED_MIC_FRAMES = 10;

    /** Device keys for remembered Macs. Called on the control thread. */
    public interface PairingKeys {
        byte[] deviceId();
        String deviceName();
        /** Stored key for this Mac, or null. */
        byte[] keyFor(byte[] hostId);
        /** The Mac saved this tablet after a correct PIN; store the derived key. */
        void onPaired(byte[] hostId, String hostName, byte[] deviceKey);
        /** The Mac no longer knows this tablet (removed there): drop the local key. */
        void onForgotten(byte[] hostId);
        /** Authenticated with a pairing-aware Mac (status: DevicePairing.STATUS_*). */
        void onAuthenticatedWith(byte[] hostId, String hostName, int status);
    }

    /** Enables remembered pairing (CAP_PAIRING). With it, connect() may pass an empty secret. */
    public void setPairingKeys(PairingKeys keys) {
        pairingKeys = keys;
    }

    public ControlClient(ThreadConfigurator threadConfigurator) {
        this.threadConfigurator = threadConfigurator == null ? ThreadConfigurator.NONE : threadConfigurator;
    }

    /**
     * Starts (or restarts) a connection. udpPort is ignored when preferTcp is set; touchInput asks
     * the host to accept touches ({@link #sendPointer}, {@link #sendScroll}).
     */
    public void connect(String host, int port, String pin, int udpPort, int reqWidth, int reqHeight, int reqFps,
            int reqBitrateKbps, boolean preferTcp, boolean touchInput, Listener listener) {
        connect(host, port, pin, udpPort, reqWidth, reqHeight, reqFps, reqBitrateKbps, preferTcp, touchInput, false, listener);
    }

    public void connect(String host, int port, String pin, int udpPort, int reqWidth, int reqHeight, int reqFps,
            int reqBitrateKbps, boolean preferTcp, boolean touchInput, boolean audioCap, Listener listener) {
        connect(host, port, pin, udpPort, reqWidth, reqHeight, reqFps, reqBitrateKbps, preferTcp, touchInput, audioCap, false, listener);
    }

    public void connect(String host, int port, String secret, int udpPort, int reqWidth, int reqHeight, int reqFps,
            int reqBitrateKbps, boolean preferTcp, boolean touchInput, boolean audioCap, boolean remoteMode, Listener listener) {
        Protocol.Endpoint endpoint = Protocol.parseEndpoint(host, port);
        if (endpoint == null) {
            throw new IllegalArgumentException("Invalid host address or WebSocket URL");
        }
        connect(endpoint, secret, udpPort, reqWidth, reqHeight, reqFps, reqBitrateKbps, preferTcp, touchInput, audioCap, remoteMode, listener);
    }

    /** One way to reach the Mac (USB, LAN, VPN or WSS) with its transport settings. */
    public static final class Route {
        public final Protocol.Endpoint endpoint;
        public final boolean tcp;
        public final boolean remote;

        public Route(Protocol.Endpoint endpoint, boolean tcp, boolean remote) {
            this.endpoint = endpoint;
            this.tcp = endpoint.useWebSocket || tcp;
            this.remote = endpoint.useWebSocket || remote;
        }
    }

    public void connect(Protocol.Endpoint endpoint, String secret, int udpPort, int reqWidth, int reqHeight, int reqFps,
            int reqBitrateKbps, boolean preferTcp, boolean touchInput, boolean audioCap, boolean remoteMode, Listener listener) {
        if (endpoint == null) {
            throw new IllegalArgumentException("The endpoint is required");
        }
        connect(Collections.singletonList(new Route(endpoint, preferTcp, remoteMode)), secret, udpPort, reqWidth,
                reqHeight, reqFps, reqBitrateKbps, touchInput, audioCap, listener);
    }

    /**
     * Connects over the first route that works, trying them in order (e.g. USB, LAN, VPN, WSS from an
     * all-in-one QR). After AUTH_OK it stays on that route; when it drops, that route is retried
     * first and the others after it.
     */
    public void connect(List<Route> candidates, String secret, int udpPort, int reqWidth, int reqHeight, int reqFps,
            int reqBitrateKbps, boolean touchInput, boolean audioCap, Listener listener) {
        if (candidates == null || candidates.isEmpty()) {
            throw new IllegalArgumentException("The endpoint is required");
        }
        boolean keyOnly = pairingKeys != null && (secret == null || secret.isEmpty());
        List<Route> routes = new ArrayList<>();
        if (keyOnly) {
            secret = "";
            routes.addAll(candidates);
        } else {
            for (Route r : candidates) {
                if (r.endpoint.useWebSocket ? Protocol.isValidTunnelSecret(secret) : Protocol.isValidSecret(secret)) {
                    routes.add(r);
                }
            }
        }
        if (routes.isEmpty()) {
            throw new IllegalArgumentException(candidates.get(0).endpoint.useWebSocket
                    ? "Tunnel passphrases must contain 12–128 characters without control characters"
                    : "Secret must be a 6-digit PIN or 12-128 char passphrase");
        }
        disconnect();
        // Locking the Mac only makes sense while the tablet's touches drive it.
        int caps = (touchInput ? Protocol.CAP_TOUCH_INPUT | Protocol.CAP_INPUT_LOCK | Protocol.CAP_SWIPE_TRACKING
                        | Protocol.CAP_HARDWARE_KEYBOARD | Protocol.CAP_MOUSE_REL : 0)
                | (audioCap ? Protocol.CAP_AUDIO : 0)
                | (micSupported ? Protocol.CAP_MIC : 0)
                | (pairingKeys != null ? DevicePairing.CAP_PAIRING : 0);
        Connection connection = new Connection(Collections.unmodifiableList(routes), secret, udpPort, reqWidth,
                reqHeight, reqFps, reqBitrateKbps, caps, listener);
        current = connection;
        connection.start();
    }

    /** The route the current connection is using (the one that authenticated, once connected). */
    public Route currentRoute() {
        Connection c = current;
        return c == null ? null : c.routes.get(c.routeIndex);
    }

    /** Sends DISCONNECT (if authenticated) and stops reconnecting. Listener calls stop. */
    public void disconnect() {
        Connection connection = current;
        current = null;
        if (connection != null) connection.stop();
    }

    /** Asks the host for a keyframe. Throttled to one request per 150 ms; returns false if dropped. */
    public boolean requestIdr(long lastGoodSeq) {
        Connection connection = current;
        return connection != null && connection.requestIdr(lastGoodSeq);
    }

    public void updateParams(int fps, int bitrateKbps) {
        Connection connection = current;
        if (connection != null) connection.updateParams(fps, bitrateKbps);
    }

    /** Touch input; dropped unless authenticated. Never blocks: the writer thread sends it. */
    public void sendPointer(int action, int button, int x, int y) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_INPUT_POINTER, Protocol.encodeInputPointer(action, button, x, y));
    }

    public void sendScroll(int phase, int dx, int dy, int x, int y) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_INPUT_SCROLL, Protocol.encodeInputScroll(phase, dx, dy, x, y));
    }

    public void sendSwipe(int fingers, int direction, int x, int y) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_INPUT_SWIPE, Protocol.encodeInputSwipe(fingers, direction, x, y));
    }

    /** Only once the host sent INPUT_FEATURES with FEATURE_SWIPE_TRACKING: older hosts drop the connection. */
    public void sendSwipeTrack(int phase, int axis, int travel, int velocity, int x, int y) {
        Connection connection = current;
        if (connection != null) {
            connection.sendInput(Protocol.MSG_INPUT_SWIPE_TRACK, Protocol.encodeInputSwipeTrack(phase, axis, travel, velocity, x, y));
        }
    }

    public void sendMoveRel(int dx, int dy) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_INPUT_MOVE_REL, Protocol.encodeInputMoveRel(dx, dy));
    }

    public void sendText(String text, boolean submitEnter) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_INPUT_TEXT, Protocol.encodeInputText(text, submitEnter));
    }

    public void sendKey(int keyCode) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_INPUT_KEY, Protocol.encodeInputKey(keyCode));
    }

    /** Only once the host sent INPUT_FEATURES with FEATURE_HARDWARE_KEYBOARD: older hosts drop the connection. */
    public void sendHardwareKey(boolean down, boolean repeat, int macKeyCode, int modifiers) {
        Connection connection = current;
        if (connection != null) {
            connection.sendInput(Protocol.MSG_INPUT_HARDWARE_KEY,
                    Protocol.encodeInputHardwareKey(down, repeat, macKeyCode, modifiers));
        }
    }

    /** Only once the host sent INPUT_FEATURES with FEATURE_MOUSE_REL. Thread-safe, never blocks. */
    public void sendMouseRel(int dx, int dy, int buttons, int wheelV, int wheelH) {
        Connection connection = current;
        if (connection != null) {
            connection.sendInput(Protocol.MSG_INPUT_MOUSE_REL, Protocol.encodeInputMouseRel(dx, dy, buttons, wheelV, wheelH));
        }
    }

    /** Declares CAP_MIC in the next HELLO: the host may then ask for the microphone. */
    public void setMicSupported(boolean supported) {
        micSupported = supported;
    }

    /** Declares CAPX_CAMERA in the next HELLO (needs the pairing identity it follows). */
    public void setCameraSupported(boolean supported) {
        cameraSupported = supported;
    }

    /** Declare the File & Terminal page (only together with remembered pairing). Before connect(). */
    public void setRemoteAccessSupported(boolean supported) {
        remoteAccessSupported = supported;
    }

    /** Declare CAPX_CLIPBOARD (only together with remembered pairing). Before connect(). */
    public void setClipboardSupported(boolean supported) {
        clipboardSupported = supported;
    }

    /** Declare CAPX_HOST_ROUTES (only together with remembered pairing). Before connect(). */
    public void setHostRoutesSupported(boolean supported) {
        hostRoutesSupported = supported;
    }

    /**
     * A Protocol.encodeClipboardText payload for the Mac's clipboard. False when there is no session
     * that declared CAPX_CLIPBOARD; the caller sends only after onClipboardStatus(true).
     */
    public boolean sendClipboard(byte[] payload) {
        Connection connection = current;
        if (connection == null || !connection.clipboardCap || !connection.authenticated) return false;
        connection.sendInput(Protocol.MSG_CLIPBOARD_DATA, payload);
        return true;
    }

    /** File / terminal messages to the host, in order, never dropped. */
    public void sendRemote(int type, byte[] payload) {
        Connection connection = current;
        if (connection != null && connection.remoteCap) connection.sendInput(type, payload);
    }

    /** One camera access unit. False when it was dropped because the link is backed up. */
    public boolean sendCameraFrame(byte[] payload) {
        Connection connection = current;
        return connection != null && connection.sendCamera(payload);
    }

    public void sendCameraStatus(byte[] payload) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_CAMERA_STATUS, payload);
    }

    /** One MicEncoder frame; dropped when the link is backed up (a live call beats a late one). */
    public void sendMicFrame(byte[] frame) {
        Connection connection = current;
        if (connection != null) connection.sendMic(frame);
    }

    public void sendMicStatus(int state) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_MIC_STATUS, Protocol.encodeMicStatus(state));
    }

    public void sendSetAudio(boolean enabled) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_SET_AUDIO, Protocol.encodeSetAudio(enabled));
    }

    public void sendSetInputLock(boolean locked) {
        Connection connection = current;
        if (connection != null) connection.sendInput(Protocol.MSG_SET_INPUT_LOCK, Protocol.encodeSetInputLock(locked));
    }

    public boolean isAuthenticated() {
        Connection connection = current;
        return connection != null && connection.authenticated;
    }

    /** The host refused us for good; carried out of the session loop to stop reconnecting. */
    private static final class FatalAuthException extends IOException {
        private static final long serialVersionUID = 1L;
        final int reason;

        FatalAuthException(int reason, String message) {
            super(message);
            this.reason = reason;
        }
    }

    private final class Connection implements Runnable {
        final List<Route> routes;
        volatile int routeIndex;
        private final int boundUdpPort;
        // The current route's settings (see useRoute).
        private volatile Protocol.Endpoint endpoint;
        private volatile String host;
        private volatile int port;
        private volatile int udpPort;
        private volatile boolean preferTcp;
        private volatile boolean remoteMode;
        private final String pin;
        private final int reqWidth;
        private final int reqHeight;
        private volatile int reqFps;
        private volatile int reqBitrateKbps;
        private final int capabilities;
        private final AtomicInteger micQueued = new AtomicInteger();
        private final AtomicInteger cameraQueued = new AtomicInteger();
        private final boolean cameraCap = cameraSupported && pairingKeys != null;
        final boolean remoteCap = remoteAccessSupported && pairingKeys != null;
        final boolean clipboardCap = clipboardSupported && pairingKeys != null;
        final boolean hostRoutesCap = hostRoutesSupported && pairingKeys != null;
        private final Listener listener;

        private final Thread reader;
        private final ScheduledExecutorService writer;
        private final Object writeLock = new Object();
        private volatile boolean stopped;
        /** Set by disconnect(): from then on the listener hears nothing more from this connection. */
        private volatile boolean userStopped;
        private volatile Closeable transportResource;
        private volatile OutputStream out;
        private volatile boolean authenticated;
        private volatile int transport;
        private boolean idrSent;
        private long lastIdrNs;
        /** Last ping round trip; a keyframe asked for takes at least this long to arrive. */
        private volatile long lastRttNs;

        // TCP fallback gate (reader thread only).
        private final Protocol.VideoHeader tcpHeader = new Protocol.VideoHeader();
        private long tcpLastSeq;
        private long tcpLastDelivered;
        private boolean tcpAwaitingKeyframe;
        /** The host paces TCP video by our acknowledgements (INPUT_FEATURES said so). */
        private volatile boolean videoAck;

        Connection(List<Route> routes, String pin, int udpPort, int reqWidth, int reqHeight, int reqFps,
                int reqBitrateKbps, int capabilities, Listener listener) {
            this.routes = routes;
            this.boundUdpPort = udpPort;
            useRoute(0);
            this.pin = pin;
            this.reqWidth = reqWidth;
            this.reqHeight = reqHeight;
            this.reqFps = reqFps;
            this.reqBitrateKbps = reqBitrateKbps;
            this.capabilities = capabilities;
            this.listener = listener;
            reader = new Thread(this, "revdesk-control");
            writer = Executors.newSingleThreadScheduledExecutor(new ThreadFactory() {
                @Override
                public Thread newThread(final Runnable runnable) {
                    Thread thread = new Thread(new Runnable() {
                        @Override
                        public void run() {
                            threadConfigurator.configure(ThreadConfigurator.CONTROL_WRITER);
                            runnable.run();
                        }
                    }, "revdesk-control-writer");
                    thread.setDaemon(true);
                    return thread;
                }
            });
        }

        void start() {
            reader.setDaemon(true);
            reader.start();
        }

        /**
         * The writer thread sends DISCONNECT and then closes the socket; the reader leaves the
         * socket open once userStopped is set so the goodbye is not cut off.
         */
        void stop() {
            final boolean sayGoodbye = authenticated;
            userStopped = true;
            stopped = true;
            try {
                writer.execute(new Runnable() {
                    @Override
                    public void run() {
                        if (sayGoodbye) {
                            try {
                                write(Protocol.MSG_DISCONNECT, null);
                            } catch (IOException ignored) {
                                // closing anyway
                            }
                        }
                        closeSocket();
                    }
                });
            } catch (RejectedExecutionException e) {
                closeSocket();
            }
            writer.shutdown();
            reader.interrupt();
        }

        private void useRoute(int index) {
            Route r = routes.get(index);
            routeIndex = index;
            endpoint = r.endpoint;
            host = r.endpoint.host;
            port = r.endpoint.port;
            preferTcp = r.tcp;
            remoteMode = r.remote;
            udpPort = r.tcp ? 0 : boundUdpPort;
        }

        @Override
        public void run() {
            threadConfigurator.configure(ThreadConfigurator.CONTROL);
            int failures = 0;
            int roundStart = 0;
            while (!stopped) {
                String reason;
                boolean wasAuthenticated = false;
                try {
                    wasAuthenticated = session();
                    reason = "connection ended";
                } catch (FatalAuthException e) {
                    stopped = true;
                    if (!userStopped) listener.onFatalError(e.reason, e.getMessage());
                    break;
                } catch (IOException e) {
                    reason = describe(e, endpoint);
                } finally {
                    boolean wasAuth = authenticated;
                    // A session that logged in and then died (timeout, Wi-Fi blip) still proved
                    // this route works: retry it first instead of walking through stale routes.
                    if (wasAuth) wasAuthenticated = true;
                    authenticated = false;
                    // Leave the socket open only when disconnect() queued a goodbye on an authenticated session.
                    if (!userStopped || !wasAuth) closeSocket();
                }
                if (stopped) break;
                if (wasAuthenticated) {
                    failures = 0;
                    roundStart = routeIndex;
                } else if (routes.size() > 1) {
                    // Not reachable this way (other network, cable out…): try the next route now and
                    // back off only after a whole round failed.
                    int next = (routeIndex + 1) % routes.size();
                    useRoute(next);
                    if (next != roundStart) {
                        notifyState(STATE_RECONNECTING, reason + " — trying " + routeLabel(routes.get(next)) + "…");
                        continue;
                    }
                }
                long[] backoff = remoteMode ? REMOTE_BACKOFF_MS : BACKOFF_MS;
                long delay = backoff[Math.min(failures, backoff.length - 1)];
                failures++;
                notifyState(STATE_RECONNECTING, reason + " — reconnecting in " + delay / 1000 + " s");
                try {
                    Thread.sleep(delay);
                } catch (InterruptedException e) {
                    break;
                }
            }
            if (!userStopped) listener.onStateChanged(STATE_STOPPED, "stopped");
        }

        /** One TCP or WebSocket connection. Returns true if it got as far as AUTH_OK. */
        private boolean session() throws IOException {
            notifyState(STATE_CONNECTING, endpoint.useWebSocket ? endpoint.displayHost() : host + ":" + port);
            // With other routes to fall back on, an unreachable LAN address should not hold things up.
            // A VPN address whose overlay is down (ZeroTier off on the tablet) only times out, so it
            // gets a few seconds before WSS is tried; WSS itself keeps the full remote timeout.
            boolean multi = routes.size() > 1;
            int connectTimeout = endpoint.useWebSocket || !multi
                    ? (remoteMode ? REMOTE_CONNECT_TIMEOUT_MS : CONNECT_TIMEOUT_MS)
                    : (remoteMode ? MULTI_ROUTE_VPN_CONNECT_TIMEOUT_MS : MULTI_ROUTE_CONNECT_TIMEOUT_MS);
            long handshakeTimeout = remoteMode ? REMOTE_HANDSHAKE_TIMEOUT_NS : HANDSHAKE_TIMEOUT_NS;
            long deadAfter = remoteMode ? REMOTE_DEAD_AFTER_NS : DEAD_AFTER_NS;
            long pingInterval = remoteMode ? REMOTE_PING_INTERVAL_MS : PING_INTERVAL_MS;

            InputStream inStream;
            InetAddress peerAddress;
            if (endpoint.useWebSocket) {
                if (stopped) throw new IOException("stopped");
                WebSocketStream ws = WebSocketStream.connect(endpoint, connectTimeout, READ_TICK_MS);
                transportResource = ws;
                if (stopped) {
                    closeSocket();
                    throw new IOException("stopped");
                }
                inStream = ws.getInputStream();
                out = ws.getOutputStream();
                peerAddress = null;
            } else {
                Socket s = new Socket();
                transportResource = s;
                if (stopped) throw new IOException("stopped");
                s.setTcpNoDelay(true);
                try {
                    s.setTrafficClass(0xB8);
                } catch (IOException ignored) {
                    // DSCP is a hint only
                }
                s.connect(new InetSocketAddress(host, port), connectTimeout);
                s.setSoTimeout(READ_TICK_MS);
                inStream = s.getInputStream();
                out = s.getOutputStream();
                peerAddress = s.getInetAddress();
            }
            Protocol.ControlFrameReader frames = new Protocol.ControlFrameReader(inStream);

            notifyState(STATE_AUTHENTICATING, endpoint.useWebSocket ? "memverifikasi passphrase" : "verifying PIN");
            PairingKeys keys = (capabilities & DevicePairing.CAP_PAIRING) != 0 ? pairingKeys : null;
            byte[] hello = Protocol.encodeHello(udpPort, reqWidth, reqHeight, reqFps, reqBitrateKbps,
                    preferTcp ? Protocol.TRANSPORT_TCP : Protocol.TRANSPORT_UDP, capabilities);
            if (keys != null) {
                hello = DevicePairing.appendIdentity(hello, keys.deviceId(), keys.deviceName());
                int ext = (cameraCap ? Protocol.CAPX_CAMERA : 0) | (remoteCap ? Protocol.CAPX_REMOTE_ACCESS : 0)
                        | (clipboardCap ? Protocol.CAPX_CLIPBOARD : 0)
                        | (hostRoutesCap ? Protocol.CAPX_HOST_ROUTES : 0);
                if (ext != 0) {
                    hello = java.util.Arrays.copyOf(hello, hello.length + 1);
                    hello[hello.length - 1] = (byte) ext;
                }
            }
            write(Protocol.MSG_HELLO, hello);
            long deadline = System.nanoTime() + handshakeTimeout;
            int type = readBefore(frames, deadline);
            if (type == Protocol.MSG_AUTH_FAIL) throw authFailure(frames);
            int challengeLength = frames.payloadLength();
            if (type != Protocol.MSG_CHALLENGE
                    || !(challengeLength == 32 || (keys != null && challengeLength >= 32 + 1 + DevicePairing.ID_SIZE))) {
                throw new Protocol.WireFormatException(Protocol.WireFormatException.INVALID_VALUE, "expected CHALLENGE");
            }
            byte[] challengePayload = frames.copyPayload();
            DevicePairing.Challenge challenge = keys != null ? DevicePairing.parseChallenge(challengePayload) : null;
            byte[] nonce = challenge != null ? challenge.nonce : challengePayload;
            boolean usedDeviceKey = false;
            byte[] proof;
            byte[] storedKey = challenge != null ? keys.keyFor(challenge.hostId) : null;
            if (challenge != null && challenge.knownDevice && storedKey != null) {
                proof = DevicePairing.computeProof(storedKey, nonce);
                usedDeviceKey = true;
            } else {
                if (challenge != null && storedKey != null) keys.onForgotten(challenge.hostId); // removed on the Mac
                if (pin.isEmpty()) {
                    throw new FatalAuthException(Protocol.AUTH_FAIL_BAD_PIN, storedKey != null
                            ? "This Mac removed the tablet from its saved devices. Enter the PIN to pair again."
                            : "This tablet is not paired with the Mac. Enter the PIN once to pair.");
                }
                proof = Protocol.computeAuthProof(pin, nonce);
            }
            write(Protocol.MSG_AUTH_PROOF, proof);
            type = readBefore(frames, deadline);
            if (type == Protocol.MSG_AUTH_FAIL) {
                IOException failure = authFailure(frames);
                if (usedDeviceKey && failure instanceof FatalAuthException
                        && ((FatalAuthException) failure).reason == Protocol.AUTH_FAIL_BAD_PIN) {
                    keys.onForgotten(challenge.hostId);
                    throw new FatalAuthException(Protocol.AUTH_FAIL_BAD_PIN,
                            "The pairing key no longer matches. Enter the PIN to pair again.");
                }
                throw failure;
            }
            if (type != Protocol.MSG_AUTH_OK) {
                throw new Protocol.WireFormatException(Protocol.WireFormatException.INVALID_VALUE, "expected AUTH_OK");
            }
            Protocol.AuthOk ok = Protocol.decodeAuthOk(frames.payload(), frames.payloadLength());
            DevicePairing.AuthOkPairing paired = challenge != null
                    ? DevicePairing.parseAuthOk(frames.payload(), frames.payloadLength()) : null;
            if (paired != null) {
                if (paired.status == DevicePairing.STATUS_NEWLY_PAIRED && !usedDeviceKey && !pin.isEmpty()) {
                    keys.onPaired(paired.hostId, paired.hostName,
                            DevicePairing.deriveDeviceKey(pin, nonce, keys.deviceId(), paired.hostId));
                }
                keys.onAuthenticatedWith(paired.hostId, paired.hostName, paired.status);
            }
            transport = ok.transport;
            tcpLastSeq = -1;
            tcpLastDelivered = -1;
            tcpAwaitingKeyframe = true;
            videoAck = false;
            synchronized (this) {
                idrSent = false;
            }
            authenticated = true;
            if (stopped) return true;
            listener.onAuthenticated(ok, peerAddress);
            notifyState(STATE_CONNECTED, endpoint.useWebSocket ? "WSS" : (ok.transport == Protocol.TRANSPORT_UDP ? "UDP" : "TCP"));

            ScheduledFuture<?> pinger = writer.scheduleAtFixedRate(new Runnable() {
                @Override
                public void run() {
                    post(Protocol.MSG_PING, Protocol.encodePing(nowMs()));
                }
            }, 0, pingInterval, TimeUnit.MILLISECONDS);
            try {
                long lastInbound = System.nanoTime();
                while (!stopped) {
                    try {
                        type = frames.read();
                    } catch (SocketTimeoutException tick) {
                        if (System.nanoTime() - lastInbound > deadAfter) {
                            throw new IOException("host has not responded for " + (deadAfter / 1_000_000_000L) + " seconds");
                        }
                        continue;
                    }
                    lastInbound = System.nanoTime();
                    if (!handle(type, frames)) break;
                }
            } finally {
                pinger.cancel(false);
            }
            return true;
        }

        /** Returns false when the host said goodbye. */
        private boolean handle(int type, Protocol.ControlFrameReader frames) throws IOException {
            byte[] payload = frames.payload();
            int length = frames.payloadLength();
            switch (type) {
                case Protocol.MSG_VIDEO_CONFIG:
                    Protocol.VideoConfig config = Protocol.decodeVideoConfig(payload, length);
                    if (!stopped) listener.onVideoConfig(config);
                    return true;
                case Protocol.MSG_TCP_VIDEO_FRAME:
                    onTcpVideo(payload, length);
                    return true;
                case Protocol.MSG_PONG:
                    long rtt = nowMs() - Protocol.decodePing(payload, length);
                    if (rtt >= 0 && rtt < 60_000) {
                        lastRttNs = rtt * 1_000_000L;
                        if (!stopped) listener.onRtt((int) rtt);
                    }
                    return true;
                case Protocol.MSG_PING:
                    post(Protocol.MSG_PONG, frames.copyPayload());
                    return true;
                case Protocol.MSG_INPUT_STATUS:
                    int inputState = Protocol.decodeInputStatus(payload, length);
                    if (!stopped) listener.onInputState(inputState);
                    return true;
                case Protocol.MSG_AUDIO_STATUS:
                    int audioState = Protocol.decodeAudioStatus(payload, length);
                    if (!stopped) listener.onAudioStatus(audioState);
                    return true;
                case Protocol.MSG_TCP_AUDIO_FRAME:
                    if (!stopped) listener.onTcpAudioFrame(payload, 0, length);
                    return true;
                case Protocol.MSG_SHOW_KEYBOARD:
                    if (!stopped) listener.onShowKeyboard();
                    return true;
                case Protocol.MSG_INPUT_LOCK_STATUS:
                    int[] lock = Protocol.decodeInputLockStatus(payload, length);
                    if (!stopped) listener.onInputLockStatus(lock[0], lock[1]);
                    return true;
                case Protocol.MSG_INPUT_FEATURES:
                    int features = Protocol.decodeInputFeatures(payload, length);
                    videoAck = (features & Protocol.FEATURE_VIDEO_ACK) != 0;
                    if (!stopped) listener.onInputFeatures(features);
                    return true;
                case Protocol.MSG_MIC_REQUEST:
                    boolean micOn = Protocol.decodeMicRequest(payload, length);
                    if (!stopped && (capabilities & Protocol.CAP_MIC) != 0) listener.onMicRequest(micOn);
                    return true;
                case Protocol.MSG_CAMERA_REQUEST:
                    Protocol.CameraRequest camera = Protocol.decodeCameraRequest(payload, length);
                    if (!stopped && cameraCap) listener.onCameraRequest(camera);
                    return true;
                case Protocol.MSG_REMOTE_STATUS:
                case Protocol.MSG_FILE_RESPONSE:
                case Protocol.MSG_FILE_CHUNK:
                case Protocol.MSG_FILE_ACK:
                case Protocol.MSG_TERMINAL_DATA:
                case Protocol.MSG_TERMINAL_CONTROL:
                    if (!stopped && remoteCap) listener.onRemoteMessage(type, payload, length);
                    return true;
                case Protocol.MSG_CLIPBOARD_STATUS:
                    boolean fromTablet = Protocol.decodeClipboardStatus(payload, length);
                    if (!stopped && clipboardCap) listener.onClipboardStatus(fromTablet);
                    return true;
                case Protocol.MSG_HOST_ROUTES:
                    List<Protocol.HostRoute> hostRoutes = Protocol.decodeHostRoutes(payload, length);
                    if (!stopped && hostRoutesCap) listener.onHostRoutes(hostRoutes);
                    return true;
                case Protocol.MSG_DISCONNECT:
                    throw new EOFException("host stopped");
                default:
                    return true; // nothing else is expected after AUTH_OK; ignore
            }
        }

        private void onTcpVideo(byte[] payload, int length) throws IOException {
            if (!tcpHeader.parseTcpVideo(payload, length)) {
                throw new Protocol.WireFormatException(Protocol.WireFormatException.TRUNCATED, "TCP_VIDEO_FRAME");
            }
            deliverTcpVideo(payload, length);
            // Only after the decoder took (or refused) the frame: the host then never queues more
            // video than the link and the decoder keep up with, which is what keeps a slow route
            // (Cloudflare) from lagging seconds behind.
            if (videoAck) post(Protocol.MSG_VIDEO_ACK, Protocol.encodeVideoAck(tcpHeader.frameSeq));
        }

        private void deliverTcpVideo(byte[] payload, int length) {
            if (transport != Protocol.TRANSPORT_TCP || length == Protocol.TCP_VIDEO_HEADER_SIZE) return;
            long seq = tcpHeader.frameSeq;
            boolean keyframe = tcpHeader.isKeyframe();
            if (tcpLastSeq >= 0) {
                int step = FrameReassembler.seqDiff(seq, tcpLastSeq);
                if (step <= 0) return;
                if (step > 1) tcpAwaitingKeyframe = true; // the host dropped a frame under backpressure
            }
            tcpLastSeq = seq;
            if (tcpAwaitingKeyframe) {
                if (!keyframe) {
                    requestIdr(tcpLastDelivered);
                    return;
                }
                tcpAwaitingKeyframe = false;
            }
            tcpLastDelivered = seq;
            if (!stopped) {
                listener.onTcpVideoFrame(payload, Protocol.TCP_VIDEO_HEADER_SIZE, length - Protocol.TCP_VIDEO_HEADER_SIZE,
                        seq, tcpHeader.ptsUs, keyframe);
            }
        }

        boolean requestIdr(long lastGoodSeq) {
            if (!authenticated || stopped) return false;
            synchronized (this) {
                long now = System.nanoTime();
                if (idrSent && now - lastIdrNs < idrIntervalNs(lastRttNs)) return false;
                idrSent = true;
                lastIdrNs = now;
            }
            post(Protocol.MSG_REQUEST_IDR, Protocol.encodeRequestIdr(Math.max(0, lastGoodSeq)));
            return true;
        }

        void sendInput(int type, byte[] payload) {
            if (authenticated && !stopped) post(type, payload);
        }

        /** About 200 ms of microphone may wait for the socket; older frames are dropped. */
        boolean sendCamera(final byte[] payload) {
            if (!authenticated || stopped || !cameraCap) return false;
            if (cameraQueued.incrementAndGet() > MAX_QUEUED_CAMERA_FRAMES) {
                cameraQueued.decrementAndGet();
                return false;
            }
            try {
                writer.execute(new Runnable() {
                    @Override
                    public void run() {
                        cameraQueued.decrementAndGet();
                        try {
                            write(Protocol.MSG_CAMERA_FRAME, payload);
                        } catch (IOException e) {
                            closeSocket();
                        }
                    }
                });
                return true;
            } catch (RejectedExecutionException ignored) {
                cameraQueued.decrementAndGet();
                return false;
            }
        }

        void sendMic(final byte[] frame) {
            if (!authenticated || stopped) return;
            if (micQueued.incrementAndGet() > MAX_QUEUED_MIC_FRAMES) {
                micQueued.decrementAndGet();
                return;
            }
            try {
                writer.execute(new Runnable() {
                    @Override
                    public void run() {
                        micQueued.decrementAndGet();
                        try {
                            write(Protocol.MSG_MIC_FRAME, frame);
                        } catch (IOException e) {
                            closeSocket();
                        }
                    }
                });
            } catch (RejectedExecutionException ignored) {
                micQueued.decrementAndGet();
            }
        }

        void updateParams(int fps, int bitrateKbps) {
            reqFps = fps;
            reqBitrateKbps = bitrateKbps;
            if (authenticated) post(Protocol.MSG_UPDATE_PARAMS, Protocol.encodeUpdateParams(fps, bitrateKbps));
        }

        private int readBefore(Protocol.ControlFrameReader frames, long deadline) throws IOException {
            while (true) {
                try {
                    return frames.read();
                } catch (SocketTimeoutException tick) {
                    if (stopped) throw new IOException("stopped");
                    if (System.nanoTime() > deadline) throw new SocketTimeoutException("host did not respond to the handshake");
                }
            }
        }

        private IOException authFailure(Protocol.ControlFrameReader frames) throws IOException {
            int reason = Protocol.decodeAuthFail(frames.payload(), frames.payloadLength());
            switch (reason) {
                case Protocol.AUTH_FAIL_BUSY:
                    return new IOException("Another tablet is using this Mac");
                case Protocol.AUTH_FAIL_BAD_PIN:
                    return new FatalAuthException(reason, "Incorrect PIN. Check the PIN shown in RevDesk on the computer you are connecting to, and verify its address.");
                case Protocol.AUTH_FAIL_BAD_VERSION:
                    return new FatalAuthException(reason, "Protocol version mismatch. Update the app and revdesk-host.");
                case Protocol.AUTH_FAIL_RATE_LIMITED:
                    return new FatalAuthException(reason, "Too many incorrect PIN attempts. Wait 30 seconds.");
                default:
                    return new FatalAuthException(reason, "Host rejected the connection (" + Protocol.authFailName(reason) + ")");
            }
        }

        /** Queues a frame on the writer thread; never blocks the caller. */
        private void post(final int type, final byte[] payload) {
            try {
                writer.execute(new Runnable() {
                    @Override
                    public void run() {
                        try {
                            write(type, payload);
                        } catch (IOException e) {
                            closeSocket(); // the reader notices and reconnects
                        }
                    }
                });
            } catch (RejectedExecutionException ignored) {
                // stopping
            }
        }

        private void write(int type, byte[] payload) throws IOException {
            byte[] frame = Protocol.encodeControlFrame(type, payload);
            synchronized (writeLock) {
                OutputStream stream = out;
                if (stream == null) throw new IOException("not connected");
                stream.write(frame);
            }
        }

        private void closeSocket() {
            Closeable res = transportResource;
            transportResource = null;
            out = null;
            if (res != null) {
                try {
                    res.close();
                } catch (IOException ignored) {
                    // already closed
                }
            }
        }

        private void notifyState(int state, String detail) {
            if (!stopped) listener.onStateChanged(state, detail);
        }
    }

    static long nowMs() {
        return System.nanoTime() / 1_000_000L;
    }

    static String routeLabel(Route r) {
        Protocol.Endpoint e = r.endpoint;
        if (e.useWebSocket) return "WSS " + e.displayHost();
        if (Protocol.isLoopbackHost(e.host)) return "USB cable";
        return (r.remote ? "VPN " : "LAN ") + e.displayHost() + ":" + e.port;
    }

    static String describe(IOException e) {
        return describe(e, null);
    }

    static String describe(IOException e, Protocol.Endpoint endpoint) {
        boolean usbCable = endpoint != null && !endpoint.useWebSocket && Protocol.isLoopbackHost(endpoint.host);
        if (e instanceof ConnectException) {
            String detail = e.getMessage() == null ? "" : e.getMessage();
            if (detail.contains("ENETUNREACH") || detail.contains("Network is unreachable")) {
                return "Tablet network is unavailable. Turn on Wi-Fi or use USB cable mode";
            }
            if (usbCable) {
                return "USB is not ready. Turn on USB cable mode in RevDesk on the Mac, connect the cable and enable USB debugging";
            }
            return "The Mac refused the connection. Check that the RevDesk host is running";
        }
        if (e instanceof NoRouteToHostException) return "The Mac is unreachable on this Wi-Fi network";
        if (e instanceof UnknownHostException) return "Unknown Mac address";
        if (e instanceof SocketTimeoutException) return "The Mac did not respond";
        if (e instanceof Protocol.WireFormatException) return "Invalid message from the host";
        if (e instanceof EOFException) return e.getMessage() == null ? "The host closed the connection" : e.getMessage();
        String message = e.getMessage();
        return message == null ? e.getClass().getSimpleName() : message;
    }
}
