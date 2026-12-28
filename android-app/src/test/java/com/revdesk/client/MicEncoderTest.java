package com.revdesk.client;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** The tablet's microphone frames must match mac-host's MicFrameCodec byte for byte. */
public final class MicEncoderTest {
    // Shared with mac-host/Tests/RevDeskCoreTests/MicFrameCodecTests.swift (testGoldenVector).
    static final short[] GOLDEN_SAMPLES = {0, 1_000, 2_500, 4_000, 3_000, 1_000, -1_000, -3_000, -2_000};
    static final String GOLDEN_MIC_FRAME_HEX = "00000007" + "3e80" + "01" + "00" + "0009" + "0000" + "00" + "00" + "707777ff09";

    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("golden vector matches Swift MicFrameCodec", MicEncoderTest::goldenVector);
        run("state carries across frames and sizes stay 20 ms", MicEncoderTest::framesAndState);
        run("protocol: CAP_MIC, MIC_* messages", MicEncoderTest::protocol);
        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " mic encoder tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void goldenVector() {
        byte[] frame = new MicEncoder().encode(7, GOLDEN_SAMPLES, GOLDEN_SAMPLES.length);
        check(Arrays.equals(frame, ProtocolAndReassemblerTest.fromHex(GOLDEN_MIC_FRAME_HEX)), "golden frame bytes");
    }

    static void framesAndState() {
        MicEncoder encoder = new MicEncoder();
        short[] pcm = new short[MicEncoder.SAMPLES_PER_FRAME];
        for (int i = 0; i < pcm.length; i++) pcm[i] = (short) (8000 * Math.sin(i * 2 * Math.PI * 440 / 16000));
        byte[] first = encoder.encode(0, pcm, pcm.length);
        byte[] second = encoder.encode(1, pcm, pcm.length);
        check(first.length == 14 + 160, "320 samples -> 174 bytes");
        check(first[10] == 0 && first[11] == 0 && first[12] == 0, "first frame starts from zero state");
        check(second[12] != 0, "second frame carries the running step index");
        check(encoder.encode(2, pcm, 0) == null, "empty frame refused");
        check(encoder.encode(2, new short[2000], 2000) == null, "oversized frame refused");
    }

    static void protocol() throws Exception {
        check(Protocol.CAP_MIC == 0x80, "CAP_MIC bit 7");
        check(Protocol.MSG_MIC_REQUEST == 0x1E && Protocol.MSG_MIC_FRAME == 0x1F && Protocol.MSG_MIC_STATUS == 0x20, "message ids");
        check(Protocol.decodeMicRequest(new byte[] {1}, 1), "MIC_REQUEST(1)");
        check(!Protocol.decodeMicRequest(new byte[] {0}, 1), "MIC_REQUEST(0)");
        boolean threw = false;
        try {
            Protocol.decodeMicRequest(new byte[] {2}, 1);
        } catch (Protocol.WireFormatException e) {
            threw = true;
        }
        check(threw, "MIC_REQUEST(2) rejected");
        check(Arrays.equals(Protocol.encodeMicStatus(Protocol.MIC_DENIED), new byte[] {2}), "MIC_STATUS encoding");
    }

    interface Body { void run() throws Exception; }

    static void run(String name, Body body) {
        try {
            body.run();
            passed++;
            System.out.println("PASS " + name);
        } catch (Throwable t) {
            failures.add(name + ": " + t);
            System.out.println("FAIL " + name + ": " + t);
        }
    }

    static void check(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
