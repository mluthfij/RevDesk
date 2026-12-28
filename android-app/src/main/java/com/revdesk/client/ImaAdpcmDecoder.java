package com.revdesk.client;

/**
 * Pure Java DVI/IMA-ADPCM stereo decoder kept byte-for-byte identical to
 * {@code mac-host/Sources/RevDeskCore/ImaAdpcmCodec.swift}. No android.* imports.
 */
public final class ImaAdpcmDecoder {
    public static final int SAMPLE_RATE = 48_000;
    public static final int CHANNELS = 2;
    public static final int SAMPLES_PER_PACKET = 960;
    public static final int MAX_SAMPLES_PER_PACKET = 1_024;
    public static final int FRAME_HEADER_SIZE = 10;
    public static final int CHANNEL_STATE_SIZE = 4;
    public static final int MAX_FRAME_BYTES =
            FRAME_HEADER_SIZE + CHANNELS * CHANNEL_STATE_SIZE + (MAX_SAMPLES_PER_PACKET * CHANNELS + 1) / 2;

    private static final int[] INDEX_TABLE = {
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8,
    };

    private static final int[] STEP_TABLE = {
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1_060, 1_166, 1_282, 1_411, 1_552, 1_707, 1_878, 2_066,
        2_272, 2_499, 2_749, 3_024, 3_327, 3_660, 4_026, 4_428, 4_871, 5_358,
        5_894, 6_484, 7_132, 7_845, 8_630, 9_493, 10_442, 11_487, 12_635, 13_899,
        15_289, 16_818, 18_500, 20_350, 22_385, 24_623, 27_086, 29_794, 32_767,
    };

    /** Reusable header view filled by {@link #decode}. */
    public static final class Header {
        public long seq;
        public int sampleRate;
        public int channels;
        public int flags;
        public int sampleCount;
    }

    private ImaAdpcmDecoder() {}

    public static int frameByteSize(int sampleCount, int channels) {
        return FRAME_HEADER_SIZE + channels * CHANNEL_STATE_SIZE + (sampleCount * channels + 1) / 2;
    }

    /**
     * Reads only the frame sequence number from a raw {@code AudioFrame} payload, or returns -1
     * when truncated.
     */
    public static long peekSeq(byte[] data, int offset, int length) {
        if (data == null || length < FRAME_HEADER_SIZE || offset < 0 || offset + length > data.length) return -1;
        return Protocol.u32(data, offset);
    }

    /**
     * Decodes one self-contained stereo {@code AudioFrame} into interleaved PCM16 samples inside
     * {@code outPcm}. Returns the decoded frame count per channel, or -1 if malformed.
     */
    public static int decode(byte[] data, int offset, int length, Header outHeader, short[] outPcm) {
        if (data == null || outPcm == null || offset < 0 || length < FRAME_HEADER_SIZE || offset + length > data.length) {
            return -1;
        }
        long seq = Protocol.u32(data, offset);
        int sampleRate = Protocol.u16(data, offset + 4);
        int channels = data[offset + 6] & 0xFF;
        int flags = data[offset + 7] & 0xFF;
        int sampleCount = Protocol.u16(data, offset + 8);
        if (sampleRate != SAMPLE_RATE || channels != CHANNELS || sampleCount < 1 || sampleCount > MAX_SAMPLES_PER_PACKET) {
            return -1;
        }
        int expectedLength = frameByteSize(sampleCount, channels);
        if (length != expectedLength || outPcm.length < sampleCount * channels) return -1;

        int stateOffset = offset + FRAME_HEADER_SIZE;
        int predL = (short) Protocol.u16(data, stateOffset);
        int idxL = data[stateOffset + 2] & 0xFF;
        int predR = (short) Protocol.u16(data, stateOffset + 4);
        int idxR = data[stateOffset + 6] & 0xFF;
        if (idxL > 88 || idxR > 88) return -1;

        int nibbleOffset = stateOffset + channels * CHANNEL_STATE_SIZE;
        for (int i = 0; i < sampleCount; i++) {
            int packed = data[nibbleOffset + i] & 0xFF;

            int leftNibble = packed & 0x0F;
            int stepL = STEP_TABLE[idxL];
            int diffL = stepL >> 3;
            if ((leftNibble & 4) != 0) diffL += stepL;
            if ((leftNibble & 2) != 0) diffL += stepL >> 1;
            if ((leftNibble & 1) != 0) diffL += stepL >> 2;
            predL += (leftNibble & 8) != 0 ? -diffL : diffL;
            if (predL > 32_767) predL = 32_767;
            else if (predL < -32_768) predL = -32_768;
            idxL += INDEX_TABLE[leftNibble];
            if (idxL > 88) idxL = 88;
            else if (idxL < 0) idxL = 0;
            outPcm[i * 2] = (short) predL;

            int rightNibble = (packed >>> 4) & 0x0F;
            int stepR = STEP_TABLE[idxR];
            int diffR = stepR >> 3;
            if ((rightNibble & 4) != 0) diffR += stepR;
            if ((rightNibble & 2) != 0) diffR += stepR >> 1;
            if ((rightNibble & 1) != 0) diffR += stepR >> 2;
            predR += (rightNibble & 8) != 0 ? -diffR : diffR;
            if (predR > 32_767) predR = 32_767;
            else if (predR < -32_768) predR = -32_768;
            idxR += INDEX_TABLE[rightNibble];
            if (idxR > 88) idxR = 88;
            else if (idxR < 0) idxR = 0;
            outPcm[i * 2 + 1] = (short) predR;
        }

        if (outHeader != null) {
            outHeader.seq = seq;
            outHeader.sampleRate = sampleRate;
            outHeader.channels = channels;
            outHeader.flags = flags;
            outHeader.sampleCount = sampleCount;
        }
        return sampleCount;
    }
}
