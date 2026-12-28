package com.revdesk.client;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.util.Log;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Talks to revdesk-inputd over the abstract socket "@revdesk-input": asks it to grab or release the
 * tablet's Bluetooth / USB mice and keyboards, and receives their raw events while grabbed.
 *
 * <p>Events arrive on this client's reader thread and are handed to the listener right there,
 * so mouse motion never waits for the main thread. Closing the socket ({@link #stop()}) makes the
 * daemon release every device at once.
 */
final class InputDaemonClient {
    private static final String TAG = "RevDeskInputd";
    private static final String SOCKET = "revdesk-input";
    private static final long RETRY_MS = 3_000;

    /** One device the daemon reads. */
    static final class Device {
        final int kind;
        final boolean grabbed;
        final String name;

        Device(int kind, boolean grabbed, String name) {
            this.kind = kind;
            this.grabbed = grabbed;
            this.name = name;
        }
    }

    interface Listener {
        /** Reader thread. connected: the daemon answers; devices: what it reads now. */
        void onDaemonDevices(boolean connected, List<Device> devices);

        /** Reader thread, only while grabbed. */
        void onDaemonMouse(int dx, int dy, int buttons, int wheelV, int wheelH);

        /** Reader thread, only while grabbed. value: 0 up, 1 down, 2 repeat. */
        void onDaemonKey(int linuxCode, int value);
    }

    private final Listener listener;
    private final Object lock = new Object();
    private Thread thread;
    private volatile boolean running;
    private LocalSocket socket;
    private OutputStream out;
    private boolean wantGrab;

    InputDaemonClient(Listener listener) {
        this.listener = listener;
    }

    void start() {
        synchronized (lock) {
            if (running) return;
            running = true;
            thread = new Thread(new Runnable() {
                @Override
                public void run() {
                    loop();
                }
            }, "revdesk-inputd-client");
            thread.setPriority(Thread.MAX_PRIORITY);
            thread.start();
        }
    }

    /** Closes the socket: the daemon releases every device. */
    void stop() {
        synchronized (lock) {
            running = false;
            wantGrab = false;
            closeSocket();
            if (thread != null) thread.interrupt();
            thread = null;
        }
    }

    /** Asks for the grab; remembered across reconnects. */
    void setGrab(boolean grab) {
        synchronized (lock) {
            if (grab == wantGrab) return;
            wantGrab = grab;
            write(grab ? "GRAB 1\n" : "GRAB 0\n");
        }
    }

    boolean isConnected() {
        synchronized (lock) {
            return socket != null;
        }
    }

    private void loop() {
        InputdLines.Parsed parsed = new InputdLines.Parsed();
        while (running) {
            LocalSocket s = new LocalSocket();
            try {
                s.connect(new LocalSocketAddress(SOCKET, LocalSocketAddress.Namespace.ABSTRACT));
                synchronized (lock) {
                    if (!running) {
                        s.close();
                        return;
                    }
                    socket = s;
                    out = s.getOutputStream();
                    if (wantGrab) write("GRAB 1\n");
                }
                read(s, parsed);
            } catch (IOException e) {
                // Not installed or not running yet: try again shortly.
            } finally {
                synchronized (lock) {
                    if (socket == s) closeSocket();
                }
                try {
                    s.close();
                } catch (IOException ignored) {
                    // Already gone.
                }
            }
            listener.onDaemonDevices(false, Collections.<Device>emptyList());
            if (!running) return;
            try {
                Thread.sleep(RETRY_MS);
            } catch (InterruptedException e) {
                return;
            }
        }
    }

    private void read(LocalSocket s, InputdLines.Parsed p) throws IOException {
        BufferedReader in = new BufferedReader(new InputStreamReader(s.getInputStream(), StandardCharsets.UTF_8));
        List<Device> pending = null;
        int expected = 0;
        String line;
        while (running && (line = in.readLine()) != null) {
            switch (InputdLines.parse(line, p)) {
                case InputdLines.MOUSE:
                    listener.onDaemonMouse(p.ints[0], p.ints[1], p.ints[2], p.ints[3], p.ints[4]);
                    break;
                case InputdLines.KEY:
                    listener.onDaemonKey(p.ints[0], p.ints[1]);
                    break;
                case InputdLines.DEVICE_COUNT:
                    expected = p.ints[0];
                    pending = new ArrayList<>();
                    if (expected == 0) listener.onDaemonDevices(true, pending);
                    break;
                case InputdLines.DEVICE:
                    if (pending == null) break;
                    pending.add(new Device(p.ints[0], p.ints[1] != 0, p.text));
                    if (pending.size() == expected) {
                        listener.onDaemonDevices(true, Collections.unmodifiableList(pending));
                        pending = null;
                    }
                    break;
                default:
                    break;
            }
        }
    }

    private void write(String line) {
        if (out == null) return;
        try {
            out.write(line.getBytes(StandardCharsets.US_ASCII));
            out.flush();
        } catch (IOException e) {
            Log.w(TAG, "write", e);
            closeSocket();
        }
    }

    private void closeSocket() {
        if (socket != null) {
            try {
                socket.shutdownInput();
            } catch (IOException ignored) {
                // Unblocks the reader either way.
            }
            try {
                socket.close();
            } catch (IOException ignored) {
                // Already gone.
            }
        }
        socket = null;
        out = null;
    }
}
