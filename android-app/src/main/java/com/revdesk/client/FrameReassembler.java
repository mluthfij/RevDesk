package com.revdesk.client;

import java.util.Arrays;

/**
 * Rebuilds H.264 frames from UDP fragments with zero heap allocation per datagram: one
 * pre-allocated frame buffer and one received-flag array, reused for every frame (no GC pauses on
 * the SM-T285's 1.5 GB of RAM).
 *
 * <p>Fragments of the current frame may arrive in any order. Low latency beats completeness: as
 * soon as a newer frame starts while the current one is incomplete (or no fragment arrives for
 * {@link #INACTIVITY_TIMEOUT_NS}), the current frame is dropped, {@link #needsIdr()} turns on and
 * every P-frame is ignored until a whole keyframe arrives. A late fragment of a frame that was
 * already completed, dropped or skipped is reported as {@link #STALE}.
 *
 * <p>Not thread-safe: use it from the receiver thread only.
 */
public final class FrameReassembler {
    public static final int NONE = 0;
    public static final int FRAME_READY = 1;
    public static final int GAP_DETECTED = 2;
    public static final int INVALID = 3;
    public static final int STALE = 4;
    public static final int IGNORED_AWAITING_KEYFRAME = 5;
    public static final int WRONG_SESSION = 6;

    /** An incomplete frame that has received nothing for this long is given up. */
    public static final long INACTIVITY_TIMEOUT_NS = 60_000_000L;

    private static final int STATE_ASSEMBLING = 1;
    private static final int STATE_COMPLETED = 2;
    private static final int STATE_DROPPED = 3;
    private static final int STATE_IGNORED = 4;

    private final int maxFrameBytes;
    private final int maxFragments;
    private final byte[] frame;
    private final boolean[] received;
    private final Protocol.VideoHeader header = new Protocol.VideoHeader();

    // The newest frame seen (assembling, completed, dropped or skipped).
    private boolean haveNewest;
    private long newestSeq;
    private int newestState;

    // The frame being assembled (valid while newestState == STATE_ASSEMBLING).
    private int fragCount;
    private int fragsReceived;
    private int frameLength;
    private boolean keyframe;
    private long ptsUs;
    private long lastPacketNs;

    private long lastCompletedSeq = -1;
    private boolean awaitingKeyframe = true;
    private boolean needsIdr;

    // The frame returned by the last FRAME_READY.
    private int readyLength;
    private long readySeq;
    private long readyPtsUs;
    private boolean readyKeyframe;

    private long framesCompleted;
    private long gapCount;
    private long invalidCount;
    private long staleCount;
    private long ignoredCount;
    private long wrongSessionCount;

    public FrameReassembler() {
        this(Protocol.MAX_FRAME_BYTES, Protocol.MAX_FRAGMENTS);
    }

    public FrameReassembler(int maxFrameBytes, int maxFragments) {
        if (maxFrameBytes <= 0 || maxFragments <= 0 || maxFragments > Protocol.MAX_FRAGMENTS) {
            throw new IllegalArgumentException("bad limits");
        }
        this.maxFrameBytes = maxFrameBytes;
        this.maxFragments = maxFragments;
        frame = new byte[maxFrameBytes];
        received = new boolean[maxFragments];
    }

    public int feed(byte[] datagram, int length, long expectedSessionId) {
        return feed(datagram, length, expectedSessionId, System.nanoTime());
    }

    /** Consumes one datagram. On {@link #FRAME_READY} the frame is in {@link #frameBuffer()}. */
    public int feed(byte[] datagram, int length, long expectedSessionId, long nowNs) {
        if (!header.parseUdp(datagram, length)) return invalid();
        if (header.fragCount > maxFragments) return invalid();
        int payloadLength = length - Protocol.UDP_HEADER_SIZE;
        boolean last = header.fragIdx == header.fragCount - 1;
        // Every fragment but the last is exactly full, which is what lets us place by index.
        if (last ? payloadLength < 1 : payloadLength != Protocol.MAX_UDP_PAYLOAD) return invalid();
        int offset = header.fragIdx * Protocol.MAX_UDP_PAYLOAD;
        if (offset + payloadLength > maxFrameBytes) return invalid();
        if (header.sessionId != expectedSessionId) {
            wrongSessionCount++;
            return WRONG_SESSION;
        }

        boolean gap = false;
        if (haveNewest) {
            int age = seqDiff(header.frameSeq, newestSeq);
            if (age < 0) return stale();
            if (age == 0) {
                if (newestState == STATE_IGNORED) return ignored();
                if (newestState != STATE_ASSEMBLING) return stale();
                if (header.fragCount != fragCount || header.isKeyframe() != keyframe) return invalid();
            } else {
                if (newestState == STATE_ASSEMBLING) {
                    dropCurrent();
                    gap = true;
                } else if (!awaitingKeyframe && seqDiff(header.frameSeq, lastCompletedSeq) > 1) {
                    markGap(); // a whole frame never arrived
                    gap = true;
                }
                if (!beginFrame(nowNs)) return gap ? GAP_DETECTED : ignored();
            }
        } else if (!beginFrame(nowNs)) {
            return ignored();
        }

        if (received[header.fragIdx]) return gap ? GAP_DETECTED : NONE; // duplicate
        System.arraycopy(datagram, Protocol.UDP_HEADER_SIZE, frame, offset, payloadLength);
        received[header.fragIdx] = true;
        fragsReceived++;
        lastPacketNs = nowNs;
        if (last) frameLength = offset + payloadLength;
        if (fragsReceived < fragCount) return gap ? GAP_DETECTED : NONE;

        newestState = STATE_COMPLETED;
        lastCompletedSeq = newestSeq;
        if (keyframe) {
            awaitingKeyframe = false;
            needsIdr = false;
        }
        readyLength = frameLength;
        readySeq = newestSeq;
        readyPtsUs = ptsUs;
        readyKeyframe = keyframe;
        framesCompleted++;
        return FRAME_READY;
    }

    /**
     * Call periodically (the receiver's socket timeout is the tick). Returns true if an incomplete
     * frame was dropped because no fragment arrived for {@link #INACTIVITY_TIMEOUT_NS}.
     */
    public boolean checkTimeout(long nowNs) {
        if (!haveNewest || newestState != STATE_ASSEMBLING || nowNs - lastPacketNs <= INACTIVITY_TIMEOUT_NS) return false;
        dropCurrent();
        return true;
    }

    /** Forget everything (new session): the next frame must be a keyframe. */
    public void reset() {
        haveNewest = false;
        newestState = 0;
        lastCompletedSeq = -1;
        awaitingKeyframe = true;
        needsIdr = false;
    }

    private boolean beginFrame(long nowNs) {
        haveNewest = true;
        newestSeq = header.frameSeq;
        if (awaitingKeyframe && !header.isKeyframe()) {
            newestState = STATE_IGNORED;
            return false;
        }
        newestState = STATE_ASSEMBLING;
        fragCount = header.fragCount;
        fragsReceived = 0;
        frameLength = -1;
        keyframe = header.isKeyframe();
        ptsUs = header.ptsUs;
        lastPacketNs = nowNs;
        Arrays.fill(received, 0, fragCount, false);
        return true;
    }

    private void dropCurrent() {
        newestState = STATE_DROPPED;
        markGap();
    }

    private void markGap() {
        gapCount++;
        awaitingKeyframe = true;
        needsIdr = true;
    }

    private int invalid() {
        invalidCount++;
        return INVALID;
    }

    private int stale() {
        staleCount++;
        return STALE;
    }

    private int ignored() {
        ignoredCount++;
        return IGNORED_AWAITING_KEYFRAME;
    }

    /** Signed distance between two 32-bit frame sequence numbers (serial number arithmetic). */
    static int seqDiff(long a, long b) {
        return (int) ((a - b) & 0xFFFFFFFFL);
    }

    // ---- Ready frame (valid until the next feed) ----

    public byte[] frameBuffer() {
        return frame;
    }

    public int frameLength() {
        return readyLength;
    }

    public long frameSeq() {
        return readySeq;
    }

    public long framePtsUs() {
        return readyPtsUs;
    }

    public boolean frameIsKeyframe() {
        return readyKeyframe;
    }

    // ---- Recovery state ----

    public boolean isAwaitingKeyframe() {
        return awaitingKeyframe;
    }

    /** True after a loss until the IDR request has been sent ({@link #clearNeedsIdr()}). */
    public boolean needsIdr() {
        return needsIdr;
    }

    public void clearNeedsIdr() {
        needsIdr = false;
    }

    /** Sequence number of the last delivered frame, or -1. */
    public long lastCompletedSeq() {
        return lastCompletedSeq;
    }

    // ---- Stats ----

    public long framesCompleted() {
        return framesCompleted;
    }

    public long gapCount() {
        return gapCount;
    }

    public long invalidCount() {
        return invalidCount;
    }

    public long staleCount() {
        return staleCount;
    }

    public long ignoredCount() {
        return ignoredCount;
    }

    public long wrongSessionCount() {
        return wrongSessionCount;
    }
}
