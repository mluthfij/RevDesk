package com.revdesk.client;

import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Process;
import android.util.Log;
import android.view.Surface;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;

/**
 * Hardware H.264 decoding straight onto the SurfaceView's surface, tuned for latency rather than
 * smoothness:
 *
 * <ul>
 *   <li>frames are queued the moment they arrive (no jitter buffer);
 *   <li>the output thread shows only the newest decoded frame and renders it "now"
 *       ({@code releaseOutputBuffer(index, System.nanoTime())}), so SurfaceFlinger drops any
 *       frame that would be late instead of queueing it;
 *   <li>realtime priority and maximum operating rate are requested from the codec;
 *   <li>csd-0/csd-1 come from the SPS/PPS inside the first keyframe (Annex-B, with start codes).
 * </ul>
 *
 * <p>{@link #submitFrame} is called from one network thread at a time; {@link #setSurface} and
 * {@link #release} from the main thread.
 */
public final class H264DecoderRenderer {
    private static final String TAG = "RevDesk";
    private static final String MIME = "video/avc";
    private static final long INPUT_WAIT_US = 20_000;
    private static final long OUTPUT_WAIT_US = 10_000;
    private static final int LATENCY_RING = 64;

    public interface Callback {
        /** The decoder lost its reference chain (dropped input, restart): ask for an IDR. */
        void onKeyframeNeeded();

        void onDecoderStarted(String codecName, boolean hardware);

        /** Called once per configured codec, when the first picture reaches the screen. */
        void onFirstFrameRendered();

        /** The decoder cannot keep up at 60 fps (or does not support it): ask the host for 30. */
        void onFpsFallbackSuggested(int fps);

        void onDecoderError(String message);
    }

    private final Callback callback;
    private final Object lock = new Object();

    // Guarded by lock.
    private Surface surface;
    private MediaCodec codec;
    private String codecName = "";
    private boolean hardware;
    private byte[] configuredSps;
    private int width = Protocol.DEFAULT_WIDTH;
    private int height = Protocol.DEFAULT_HEIGHT;
    private int fps = Protocol.DEFAULT_FPS;
    private String preferredCodec;
    private boolean awaitingKeyframe = true;
    private int failedCandidates;
    private Thread outputThread;
    private volatile boolean outputRunning;
    private long inputDropWindowStartNs;
    private int inputDropsInWindow;
    private boolean fallbackSuggested;

    // Decode latency: queue time per presentation timestamp, matched on output.
    private final long[] ringPts = new long[LATENCY_RING];
    private final long[] ringQueuedNs = new long[LATENCY_RING];
    private int ringNext;

    // Stats (written by codec threads, read by the HUD).
    private volatile long framesQueued;
    private volatile long framesRendered;
    private volatile long framesSkipped;
    private volatile long inputDrops;
    private volatile long latencySumUs;
    private volatile long latencySamples;
    // Frames queued after a frame while it was inside the decoder, waiting to be decoded or held
    // back: 0 for a decoder that outputs every frame at once. The SM-T285 holds each frame until
    // the next one arrives, and at 1280x800@60 it runs near its limit, so it shows about 3.5.
    private long depthSum;
    private long lastDepthX100;

    public H264DecoderRenderer(Callback callback) {
        this.callback = callback;
    }

    /** "" or null = automatic (hardware first). */
    public void setPreferredCodec(String name) {
        synchronized (lock) {
            preferredCodec = name == null || name.isEmpty() ? null : name;
        }
    }

    /** Size and rate granted by the host (AUTH_OK). A change takes effect at the next keyframe. */
    public void setStreamFormat(int width, int height, int fps) {
        synchronized (lock) {
            if (width != this.width || height != this.height) releaseCodecLocked();
            this.width = width;
            this.height = height;
            this.fps = fps;
            fallbackSuggested = false;
            awaitingKeyframe = true;
        }
    }

    public void setSurface(Surface surface) {
        synchronized (lock) {
            if (surface == this.surface) return;
            releaseCodecLocked();
            this.surface = surface;
            awaitingKeyframe = true;
        }
    }

    public void release() {
        synchronized (lock) {
            releaseCodecLocked();
            awaitingKeyframe = true;
        }
    }

    /**
     * Queues one Annex-B access unit. Returns false if it could not be decoded (no surface, no
     * input buffer within 20 ms, codec failure, or a P-frame while waiting for a keyframe); the
     * caller should then request an IDR.
     */
    public boolean submitFrame(byte[] data, int offset, int length, long ptsUs, boolean keyframe) {
        synchronized (lock) {
            if (surface == null || !surface.isValid()) return false;
            if (keyframe) {
                byte[][] sets = Protocol.extractParameterSets(data, offset, length);
                if (sets != null && (codec == null || !Arrays.equals(sets[0], configuredSps))) {
                    releaseCodecLocked();
                    startCodecLocked(sets[0], sets[1]);
                }
            }
            if (codec == null) return false;
            if (awaitingKeyframe && !keyframe) return false;
            try {
                int index = codec.dequeueInputBuffer(INPUT_WAIT_US);
                if (index < 0) {
                    noteInputDrop();
                    return false;
                }
                ByteBuffer buffer = codec.getInputBuffer(index);
                if (buffer == null || buffer.capacity() < length) {
                    codec.queueInputBuffer(index, 0, 0, ptsUs, 0);
                    Log.w(TAG, "frame of " + length + " bytes exceeds the decoder input buffer");
                    awaitingKeyframe = true;
                    return false;
                }
                buffer.clear();
                buffer.put(data, offset, length);
                recordQueued(ptsUs);
                codec.queueInputBuffer(index, 0, length, ptsUs, keyframe ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0);
                framesQueued++;
                if (keyframe) awaitingKeyframe = false;
                return true;
            } catch (RuntimeException e) { // IllegalStateException / CodecException
                Log.w(TAG, "decoder failed, restarting at the next keyframe", e);
                releaseCodecLocked();
                return false;
            }
        }
    }

    private void noteInputDrop() {
        inputDrops++;
        awaitingKeyframe = true;
        long now = System.nanoTime();
        if (now - inputDropWindowStartNs > 5_000_000_000L) {
            inputDropWindowStartNs = now;
            inputDropsInWindow = 0;
        }
        if (++inputDropsInWindow >= 3 && fps > 30 && !fallbackSuggested) {
            fallbackSuggested = true;
            callback.onFpsFallbackSuggested(30);
        }
    }

    private void startCodecLocked(byte[] sps, byte[] pps) {
        List<String> candidates = candidates();
        if (candidates.isEmpty()) {
            callback.onDecoderError("Tidak ada decoder H.264 di perangkat ini");
            return;
        }
        for (int i = 0; i < candidates.size(); i++) {
            String name = candidates.get((i + failedCandidates) % candidates.size());
            MediaCodec created = configure(name, sps, pps, true);
            if (created == null) created = configure(name, sps, pps, false); // some ROMs reject operating-rate
            if (created == null) continue;
            codec = created;
            codecName = name;
            hardware = !isSoftware(name);
            configuredSps = sps;
            awaitingKeyframe = true;
            if (fps > 30 && !supportsRate(name, width, height, fps) && !fallbackSuggested) {
                fallbackSuggested = true;
                callback.onFpsFallbackSuggested(30);
            }
            startOutputThread(created);
            Log.i(TAG, "decoder " + name + " " + width + "x" + height + (hardware ? " (hardware)" : " (software)"));
            callback.onDecoderStarted(name, hardware);
            return;
        }
        failedCandidates++;
        callback.onDecoderError("Decoder H.264 gagal dikonfigurasi untuk " + width + "x" + height);
    }

    private MediaCodec configure(String name, byte[] sps, byte[] pps, boolean withOperatingRate) {
        MediaCodec created = null;
        try {
            created = MediaCodec.createByCodecName(name);
            MediaFormat format = MediaFormat.createVideoFormat(MIME, width, height);
            format.setByteBuffer("csd-0", ByteBuffer.wrap(sps));
            format.setByteBuffer("csd-1", ByteBuffer.wrap(pps));
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, Math.max(width * height, 512 * 1_024));
            format.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
            format.setInteger(MediaFormat.KEY_PRIORITY, 0); // realtime
            if (withOperatingRate) format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE);
            // Low-latency switches: the Android 11 key and Qualcomm's vendor keys. Codecs that do
            // not know them ignore them.
            format.setInteger("low-latency", 1);
            format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1);
            format.setInteger("vendor.qti-ext-dec-picture-order.enable", 1);
            created.configure(format, surface, null, 0);
            created.start();
            return created;
        } catch (IOException | RuntimeException e) {
            Log.w(TAG, "configure " + name + (withOperatingRate ? " +operating-rate" : "") + " failed: " + e);
            if (created != null) created.release();
            return null;
        }
    }

    private void startOutputThread(final MediaCodec active) {
        outputRunning = true;
        outputThread = new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
                } catch (RuntimeException e) {
                    Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY);
                }
                drainLoop(active);
            }
        }, "revdesk-decoder-out");
        outputThread.start();
    }

    private void drainLoop(MediaCodec active) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        MediaCodec.BufferInfo newer = new MediaCodec.BufferInfo();
        boolean firstRendered = false;
        try {
            while (outputRunning) {
                int index = active.dequeueOutputBuffer(info, OUTPUT_WAIT_US);
                if (index < 0) continue; // try-again, format or buffers changed
                // Something newer already decoded? Then this one is stale: skip it.
                while (true) {
                    int next = active.dequeueOutputBuffer(newer, 0);
                    if (next < 0) break;
                    active.releaseOutputBuffer(index, false);
                    framesSkipped++;
                    index = next;
                    MediaCodec.BufferInfo swap = info;
                    info = newer;
                    newer = swap;
                }
                active.releaseOutputBuffer(index, System.nanoTime());
                framesRendered++;
                recordLatency(info.presentationTimeUs);
                if (!firstRendered) {
                    firstRendered = true;
                    callback.onFirstFrameRendered();
                }
            }
        } catch (RuntimeException e) {
            if (outputRunning) {
                Log.w(TAG, "decoder output failed", e);
                callback.onKeyframeNeeded();
            }
        }
    }

    private void releaseCodecLocked() {
        outputRunning = false;
        Thread thread = outputThread;
        outputThread = null;
        if (thread != null) {
            try {
                thread.join(200);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        MediaCodec old = codec;
        codec = null;
        configuredSps = null;
        if (old != null) {
            try {
                old.stop();
            } catch (RuntimeException ignored) {
                // already broken
            }
            old.release();
        }
    }

    private void recordQueued(long ptsUs) {
        synchronized (ringPts) {
            ringPts[ringNext] = ptsUs;
            ringQueuedNs[ringNext] = System.nanoTime();
            ringNext = (ringNext + 1) % LATENCY_RING;
        }
    }

    private void recordLatency(long ptsUs) {
        long now = System.nanoTime();
        synchronized (ringPts) {
            for (int i = 0; i < LATENCY_RING; i++) {
                if (ringPts[i] == ptsUs && ringQueuedNs[i] != 0) {
                    latencySumUs += (now - ringQueuedNs[i]) / 1_000;
                    depthSum += (ringNext - 1 - i + LATENCY_RING) % LATENCY_RING;
                    latencySamples++;
                    ringQueuedNs[i] = 0;
                    return;
                }
            }
        }
    }

    // ---- Codec discovery ----

    private List<String> candidates() {
        List<String> all = listAvcDecoders();
        if (preferredCodec != null && all.remove(preferredCodec)) all.add(0, preferredCodec);
        return all;
    }

    /** Hardware decoders first (the SM-T285's Spreadtrum decoder first of all), software last. */
    public static List<String> listAvcDecoders() {
        List<String> hardwareCodecs = new ArrayList<>();
        List<String> softwareCodecs = new ArrayList<>();
        for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
            if (info.isEncoder()) continue;
            String name = info.getName();
            if (name.toLowerCase(Locale.US).endsWith(".secure")) continue;
            for (String type : info.getSupportedTypes()) {
                if (!type.equalsIgnoreCase(MIME)) continue;
                (isSoftware(name) ? softwareCodecs : hardwareCodecs).add(name);
                break;
            }
        }
        List<String> ordered = new ArrayList<>();
        for (String preferred : new String[] {"OMX.sprd.h264.decoder", "OMX.vpu.video_decoder.avc"}) {
            if (hardwareCodecs.remove(preferred)) ordered.add(preferred);
        }
        ordered.addAll(hardwareCodecs);
        ordered.addAll(softwareCodecs);
        return ordered;
    }

    static boolean isSoftware(String name) {
        String lower = name.toLowerCase(Locale.US);
        return lower.startsWith("omx.google.") || lower.startsWith("c2.android.") || lower.contains(".sw.")
                || lower.startsWith("omx.ffmpeg.");
    }

    private static boolean supportsRate(String name, int width, int height, int fps) {
        try {
            for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
                if (!info.getName().equals(name)) continue;
                MediaCodecInfo.VideoCapabilities video = info.getCapabilitiesForType(MIME).getVideoCapabilities();
                return video == null || video.areSizeAndRateSupported(width, height, fps);
            }
        } catch (RuntimeException ignored) {
            // capability query unsupported: assume yes
        }
        return true;
    }

    // ---- Stats ----

    public String codecName() {
        synchronized (lock) {
            return codecName;
        }
    }

    public boolean isHardware() {
        synchronized (lock) {
            return hardware;
        }
    }

    public long framesRendered() {
        return framesRendered;
    }

    public long framesSkipped() {
        return framesSkipped;
    }

    public long inputDrops() {
        return inputDrops;
    }

    public long framesQueued() {
        return framesQueued;
    }

    /** Average queue-to-output time since the last call, in microseconds (0 if no samples). */
    public long takeAverageDecodeLatencyUs() {
        synchronized (ringPts) {
            long average = latencySamples == 0 ? 0 : latencySumUs / latencySamples;
            lastDepthX100 = latencySamples == 0 ? 0 : depthSum * 100 / latencySamples;
            latencySumUs = 0;
            depthSum = 0;
            latencySamples = 0;
            return average;
        }
    }

    /** Frames the decoder held back on average, over the window of the last latency call. */
    public double lastAverageDecodeDepth() {
        synchronized (ringPts) {
            return lastDepthX100 / 100.0;
        }
    }
}
