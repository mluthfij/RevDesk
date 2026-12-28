package com.revdesk.client;

/**
 * Mono IMA-ADPCM encoder for the tablet's microphone, byte-for-byte identical to
 * {@code mac-host/Sources/RevDeskCore/MicFrameCodec.swift}. No android.* imports.
 *
 * <p>Frame: seq u32 · sampleRate u16 (16000) · channels u8 (1) · flags u8 · sampleCount u16 ·
 * predictor i16 · stepIndex u8 · reserved u8 · ceil(n / 2) bytes, low nibble first. Each frame
 * carries the codec state before its first sample, so a lost frame never corrupts the next.
 */
public final class MicEncoder {
    public static final int SAMPLE_RATE = 16_000;
    public static final int SAMPLES_PER_FRAME = 320; // 20 ms
    public static final int MAX_SAMPLES_PER_FRAME = 1_024;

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

    private int predictor;
    private int stepIndex;

    public static int frameByteSize(int sampleCount) {
        return 14 + (sampleCount + 1) / 2;
    }

    public void reset() {
        predictor = 0;
        stepIndex = 0;
    }

    /** Encodes {@code count} samples from {@code pcm}; returns null for 0 or too many samples. */
    public byte[] encode(long seq, short[] pcm, int count) {
        if (pcm == null || count < 1 || count > MAX_SAMPLES_PER_FRAME || count > pcm.length) return null;
        byte[] out = new byte[frameByteSize(count)];
        out[0] = (byte) (seq >>> 24);
        out[1] = (byte) (seq >>> 16);
        out[2] = (byte) (seq >>> 8);
        out[3] = (byte) seq;
        out[4] = (byte) (SAMPLE_RATE >>> 8);
        out[5] = (byte) SAMPLE_RATE;
        out[6] = 1;
        out[7] = 0;
        out[8] = (byte) (count >>> 8);
        out[9] = (byte) count;
        out[10] = (byte) (predictor >>> 8);
        out[11] = (byte) predictor;
        out[12] = (byte) stepIndex;
        out[13] = 0;
        int o = 14;
        for (int i = 0; i < count; i += 2) {
            int low = encodeSample(pcm[i]);
            int high = i + 1 < count ? encodeSample(pcm[i + 1]) : 0;
            out[o++] = (byte) ((low & 0x0F) | ((high & 0x0F) << 4));
        }
        return out;
    }

    private int encodeSample(short sample) {
        int step = STEP_TABLE[stepIndex];
        int diff = sample - predictor;
        int nibble = 0;
        if (diff < 0) {
            nibble = 8;
            diff = -diff;
        }
        int vpdiff = step >> 3;
        if (diff >= step) {
            nibble |= 4;
            diff -= step;
            vpdiff += step;
        }
        int half = step >> 1;
        if (diff >= half) {
            nibble |= 2;
            diff -= half;
            vpdiff += half;
        }
        int quarter = step >> 2;
        if (diff >= quarter) {
            nibble |= 1;
            vpdiff += quarter;
        }
        predictor += (nibble & 8) != 0 ? -vpdiff : vpdiff;
        if (predictor > 32_767) predictor = 32_767;
        if (predictor < -32_768) predictor = -32_768;
        stepIndex += INDEX_TABLE[nibble];
        if (stepIndex < 0) stepIndex = 0;
        if (stepIndex > 88) stepIndex = 88;
        return nibble;
    }
}
