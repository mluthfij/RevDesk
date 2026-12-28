package com.revdesk.client;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.Locale;
import java.util.Map;

/**
 * Finds running revdesk-host instances over DNS-SD ({@code _revdesk._tcp}) with NsdManager.
 *
 * <p>Android 7's NsdManager fails {@code resolveService} with FAILURE_ALREADY_ACTIVE when two
 * resolves overlap, so services are resolved strictly one at a time from a queue. All callbacks
 * arrive on the main thread; use the class from the main thread only.
 */
public final class DiscoveryClient {
    private static final String TAG = "RevDesk";
    private static final int MAX_RESOLVE_ATTEMPTS = 3;
    private static final long RESOLVE_RETRY_MS = 500;

    public static final class DiscoveredHost {
        public final String name;
        public final String host;
        public final int port;
        /** The Mac's pairing id from the TXT record ({@code id}), or "" for hosts that predate it. */
        public final String hostIdHex;

        public DiscoveredHost(String name, String host, int port, String hostIdHex) {
            this.name = name;
            this.host = host;
            this.port = port;
            this.hostIdHex = hostIdHex == null ? "" : hostIdHex;
        }

        @Override
        public String toString() {
            return name + "\n" + host + ":" + port;
        }
    }

    public interface Listener {
        void onServiceFound(DiscoveredHost host);

        void onServiceLost(String name);
    }

    private static final class PendingResolve {
        final NsdServiceInfo info;
        final int attempts;

        PendingResolve(NsdServiceInfo info, int attempts) {
            this.info = info;
            this.attempts = attempts;
        }
    }

    private final NsdManager nsd;
    private final WifiManager wifi;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ArrayDeque<PendingResolve> queue = new ArrayDeque<>();
    private NsdManager.DiscoveryListener discovery;
    private WifiManager.MulticastLock multicastLock;
    private Listener listener;
    private boolean resolving;
    private int generation;

    public DiscoveryClient(Context context) {
        Context app = context.getApplicationContext();
        nsd = (NsdManager) app.getSystemService(Context.NSD_SERVICE);
        wifi = (WifiManager) app.getSystemService(Context.WIFI_SERVICE);
    }

    public void start(Listener listener) {
        stop();
        this.listener = listener;
        final int gen = ++generation;
        if (wifi != null) {
            // Some Wi-Fi drivers filter multicast (mDNS) unless an app holds this lock.
            multicastLock = wifi.createMulticastLock("RevDesk:mdns");
            multicastLock.setReferenceCounted(false);
            multicastLock.acquire();
        }
        discovery = new NsdManager.DiscoveryListener() {
            @Override
            public void onStartDiscoveryFailed(String serviceType, int errorCode) {
                Log.w(TAG, "discovery start failed: " + errorCode);
            }

            @Override
            public void onStopDiscoveryFailed(String serviceType, int errorCode) {
                Log.w(TAG, "discovery stop failed: " + errorCode);
            }

            @Override
            public void onDiscoveryStarted(String serviceType) {}

            @Override
            public void onDiscoveryStopped(String serviceType) {}

            @Override
            public void onServiceFound(final NsdServiceInfo info) {
                main.post(new Runnable() {
                    @Override
                    public void run() {
                        if (gen != generation) return;
                        queue.add(new PendingResolve(info, 1));
                        resolveNext();
                    }
                });
            }

            @Override
            public void onServiceLost(final NsdServiceInfo info) {
                main.post(new Runnable() {
                    @Override
                    public void run() {
                        if (gen != generation || DiscoveryClient.this.listener == null) return;
                        DiscoveryClient.this.listener.onServiceLost(info.getServiceName());
                    }
                });
            }
        };
        try {
            nsd.discoverServices(Protocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discovery);
        } catch (RuntimeException e) {
            Log.w(TAG, "discovery unavailable", e);
            discovery = null;
        }
    }

    /** Discovery is registered and reporting to a listener. */
    public boolean isRunning() {
        return discovery != null && listener != null;
    }

    public void stop() {
        generation++;
        queue.clear();
        resolving = false;
        if (discovery != null) {
            try {
                nsd.stopServiceDiscovery(discovery);
            } catch (RuntimeException ignored) {
                // listener was never registered (start failed)
            }
            discovery = null;
        }
        if (multicastLock != null) {
            if (multicastLock.isHeld()) multicastLock.release();
            multicastLock = null;
        }
        listener = null;
    }

    /** TXT {@code id}: 32 hex characters, else "". */
    private static String hostIdOf(NsdServiceInfo info) {
        try {
            Map<String, byte[]> attributes = info.getAttributes();
            byte[] raw = attributes == null ? null : attributes.get("id");
            if (raw == null) return "";
            String id = new String(raw, StandardCharsets.US_ASCII).trim();
            byte[] bytes = DevicePairing.unhex(id);
            return bytes != null && bytes.length == DevicePairing.ID_SIZE ? id.toLowerCase(Locale.US) : "";
        } catch (RuntimeException e) {
            return "";
        }
    }

    // resolveService()/getHost() are deprecated from API 34, but they are the only resolve API on
    // the SM-T285's Android 7.1 (API 25).
    @SuppressWarnings("deprecation")
    private void resolveNext() {
        if (resolving || listener == null) return;
        final PendingResolve next = queue.poll();
        if (next == null) return;
        resolving = true;
        final int gen = generation;
        try {
            nsd.resolveService(next.info, new NsdManager.ResolveListener() {
                @Override
                public void onResolveFailed(final NsdServiceInfo info, final int errorCode) {
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (gen != generation) return;
                            resolving = false;
                            if (next.attempts < MAX_RESOLVE_ATTEMPTS) {
                                main.postDelayed(new Runnable() {
                                    @Override
                                    public void run() {
                                        if (gen != generation) return;
                                        queue.add(new PendingResolve(next.info, next.attempts + 1));
                                        resolveNext();
                                    }
                                }, RESOLVE_RETRY_MS);
                            } else {
                                Log.w(TAG, "resolve failed: " + errorCode);
                            }
                            resolveNext();
                        }
                    });
                }

                @Override
                public void onServiceResolved(final NsdServiceInfo info) {
                    main.post(new Runnable() {
                        @Override
                        public void run() {
                            if (gen != generation) return;
                            resolving = false;
                            InetAddress address = info.getHost();
                            if (address != null && listener != null) {
                                listener.onServiceFound(new DiscoveredHost(
                                        info.getServiceName(), address.getHostAddress(), info.getPort(), hostIdOf(info)));
                            }
                            resolveNext();
                        }
                    });
                }
            });
        } catch (RuntimeException e) {
            resolving = false;
            Log.w(TAG, "resolve unavailable", e);
        }
    }
}
