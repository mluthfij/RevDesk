package com.revdesk.client;

import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.util.Locale;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * Desktop stand-in for the tablet: connects to a running revdesk-host with the app's own
 * ControlClient and UdpVideoReceiver, then reports what arrives. Run it with smoke.sh.
 *
 * <pre>
 * DesktopSmokeClient host port pin [seconds] [udp|tcp] [out.h264]
 * </pre>
 *
 * Exit status: 0 = authenticated, 1 = not authenticated (wrong PIN, host down, ...).
 */
public final class DesktopSmokeClient {
    private static final Object lock = new Object();
    private static long startNs;
    private static long authNs;
    private static long firstFrameNs;
    private static int frames;
    private static int keyframes;
    private static long bytes;
    private static int keyframeRequests;
    private static int rttCount;
    private static long rttSum;
    private static int rttMax;
    private static OutputStream out;

    public static void main(String[] args) throws Exception {
        if (args.length < 3) {
            System.err.println("usage: DesktopSmokeClient host port pin [seconds] [udp|tcp] [out.h264]");
            System.exit(64);
        }
        final String host = args[0];
        final int port = Integer.parseInt(args[1]);
        final String pin = args[2];
        final int seconds = args.length > 3 ? Integer.parseInt(args[3]) : 10;
        final boolean tcp = args.length > 4 && args[4].equalsIgnoreCase("tcp");
        if (args.length > 5) out = new FileOutputStream(args[5]);

        final ControlClient control = new ControlClient(null);
        final UdpVideoReceiver receiver = new UdpVideoReceiver(null);
        final CountDownLatch done = new CountDownLatch(1);
        final UdpVideoReceiver.FrameCallback sink = new UdpVideoReceiver.FrameCallback() {
            @Override
            public void onFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe) {
                record(data, offset, length, keyframe);
            }

            @Override
            public void onKeyframeNeeded(long lastGoodSeq) {
                synchronized (lock) {
                    keyframeRequests++;
                }
                control.requestIdr(lastGoodSeq);
            }
        };

        int udpPort = tcp ? 0 : receiver.bind();
        startNs = System.nanoTime();
        log("connecting to " + host + ":" + port + " via " + (tcp ? "TCP" : "UDP (local port " + udpPort + ")"));
        control.connect(host, port, pin, udpPort, 1280, 800, 60, 2500, tcp, false, new ControlClient.Listener() {
            @Override
            public void onStateChanged(int state, String detail) {
                log("state " + stateName(state) + ": " + detail);
            }

            @Override
            public void onAuthenticated(Protocol.AuthOk session, InetAddress hostAddress) {
                authNs = System.nanoTime();
                log(String.format(Locale.US, "AUTH_OK after %d ms: %dx%d @ %d fps, %s", ms(authNs - startNs), session.width,
                        session.height, session.fps, session.transport == Protocol.TRANSPORT_UDP ? "UDP" : "TCP"));
                if (session.transport == Protocol.TRANSPORT_UDP) {
                    try {
                        receiver.start(session.sessionId, hostAddress, sink);
                    } catch (IOException e) {
                        log("UDP receiver failed: " + e);
                    }
                }
            }

            @Override
            public void onVideoConfig(Protocol.VideoConfig config) {
                log("VIDEO_CONFIG: SPS " + config.sps.length + " B, PPS " + config.pps.length + " B");
            }

            @Override
            public void onInputState(int inputState) {
                log("INPUT_STATUS: " + inputState);
            }

            @Override
            public void onTcpVideoFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe) {
                record(data, offset, length, keyframe);
            }

            @Override
            public void onRtt(int rttMs) {
                synchronized (lock) {
                    rttCount++;
                    rttSum += rttMs;
                    rttMax = Math.max(rttMax, rttMs);
                }
            }

            @Override
            public void onFatalError(int authFailReason, String message) {
                log("FATAL " + Protocol.authFailName(authFailReason) + ": " + message);
                done.countDown();
            }
        });

        done.await(seconds, TimeUnit.SECONDS);
        control.disconnect();
        receiver.close();
        Thread.sleep(300); // let DISCONNECT leave
        if (out != null) out.close();

        synchronized (lock) {
            double window = authNs == 0 ? 0 : (System.nanoTime() - authNs) / 1e9;
            System.out.println();
            System.out.println("authenticated : " + (authNs != 0));
            System.out.println(String.format(Locale.US, "frames        : %d (%d keyframes) in %.1f s -> %.1f fps", frames, keyframes,
                    window, window > 0 ? frames / window : 0.0));
            System.out.println(String.format(Locale.US, "bitrate       : %.0f kbps", window > 0 ? bytes * 8 / window / 1000 : 0.0));
            System.out.println("first frame   : " + (firstFrameNs == 0 ? "-" : ms(firstFrameNs - authNs) + " ms after AUTH_OK"));
            System.out.println("udp gaps      : " + receiver.gapCount() + ", keyframe requests " + keyframeRequests);
            System.out.println("rtt           : " + (rttCount == 0 ? "-"
                    : String.format(Locale.US, "avg %.1f ms, max %d ms (%d pings)", rttSum / (double) rttCount, rttMax, rttCount)));
        }
        System.exit(authNs != 0 ? 0 : 1);
    }

    private static void record(byte[] data, int offset, int length, boolean keyframe) {
        synchronized (lock) {
            if (firstFrameNs == 0) firstFrameNs = System.nanoTime();
            frames++;
            if (keyframe) keyframes++;
            bytes += length;
            if (out != null) {
                try {
                    out.write(data, offset, length);
                } catch (IOException e) {
                    log("write failed: " + e);
                }
            }
        }
    }

    private static String stateName(int state) {
        switch (state) {
            case ControlClient.STATE_CONNECTING: return "CONNECTING";
            case ControlClient.STATE_AUTHENTICATING: return "AUTHENTICATING";
            case ControlClient.STATE_CONNECTED: return "CONNECTED";
            case ControlClient.STATE_RECONNECTING: return "RECONNECTING";
            default: return "STOPPED";
        }
    }

    private static long ms(long ns) {
        return ns / 1_000_000;
    }

    private static void log(String message) {
        System.out.println(String.format(Locale.US, "[%6d ms] %s", ms(System.nanoTime() - startNs), message));
    }

    private DesktopSmokeClient() {}
}
