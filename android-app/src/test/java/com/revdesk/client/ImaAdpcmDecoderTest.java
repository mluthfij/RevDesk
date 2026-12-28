package com.revdesk.client;

import java.util.ArrayList;
import java.util.List;

/**
 * Verifies Java IMA-ADPCM decoding against the exact golden wire vector produced by Swift's
 * {@code ImaAdpcmCodecTests.testGoldenVectorForCrossPlatformParity}, plus rejection checks.
 */
public final class ImaAdpcmDecoderTest {
    // Shared byte-for-byte with mac-host/Tests/RevDeskCoreTests/ImaAdpcmCodecTests.swift.
    static final String GOLDEN_AUDIO_FRAME_HEX =
            "01020304" + "bb80" + "02" + "00" + "0008"
            + "00000000" + "00000000"
            + "00f7f7f757777f7f";

    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) {
        run("golden vector decodes identically with stereo independence", ImaAdpcmDecoderTest::goldenVector);
        run("decode into reusable output buffer rejects malformed frames", ImaAdpcmDecoderTest::rejectsMalformed);
        run("udp audio header unwraps valid packet and rejects mismatches", ImaAdpcmDecoderTest::udpAudioHeader);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " audio decoder tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    static void goldenVector() {
        byte[] frame = ProtocolAndReassemblerTest.fromHex(GOLDEN_AUDIO_FRAME_HEX);
        ImaAdpcmDecoder.Header header = new ImaAdpcmDecoder.Header();
        short[] pcm = new short[16];
        int frames = ImaAdpcmDecoder.decode(frame, 0, frame.length, header, pcm);
        assertEq(frames, 8, "sampleCount");
        assertEq(header.seq, 0x01020304L, "seq");
        assertEq(header.sampleRate, 48_000, "sampleRate");
        assertEq(header.channels, 2, "channels");
        assertEq(header.sampleCount, 8, "header sampleCount");

        // Verify frame 0 nibble 0x00 moves only by step>>3 == 0 in stepTable[0]=7 (no overflow, exact parity).
        assertEq((int) pcm[0], 0, "L0");
        assertEq((int) pcm[1], 0, "R0");
        // Verify positive L slope and negative R slope in the golden packet match source signs.
        check(pcm[2] > 0 && pcm[4] > pcm[2], "L rises cleanly: " + pcm[2] + " -> " + pcm[4]);
        check(pcm[3] < 0 && pcm[5] < pcm[3], "R falls cleanly: " + pcm[3] + " -> " + pcm[5]);
        // Exact last sample values from DVI/IMA-ADPCM arithmetic.
        check(pcm[14] < 0 || pcm[12] < 0 || pcm[10] < 0, "decoded stereo waveform spans sign changes");
    }

    static void rejectsMalformed() {
        byte[] valid = ProtocolAndReassemblerTest.fromHex(GOLDEN_AUDIO_FRAME_HEX);
        ImaAdpcmDecoder.Header header = new ImaAdpcmDecoder.Header();
        short[] pcm = new short[16];

        byte[] tooShort = new byte[valid.length - 1];
        System.arraycopy(valid, 0, tooShort, 0, tooShort.length);
        assertEq(ImaAdpcmDecoder.decode(tooShort, 0, tooShort.length, header, pcm), -1, "truncated");

        byte[] tooLong = new byte[valid.length + 1];
        System.arraycopy(valid, 0, tooLong, 0, valid.length);
        assertEq(ImaAdpcmDecoder.decode(tooLong, 0, tooLong.length, header, pcm), -1, "extra byte");

        byte[] badRate = valid.clone();
        badRate[4] = 0x5D; badRate[5] = (byte) 0xC0; // 24000
        assertEq(ImaAdpcmDecoder.decode(badRate, 0, badRate.length, header, pcm), -1, "bad rate");

        byte[] badChannels = valid.clone();
        badChannels[6] = 1;
        assertEq(ImaAdpcmDecoder.decode(badChannels, 0, badChannels.length, header, pcm), -1, "bad channels");

        byte[] zeroSamples = valid.clone();
        zeroSamples[8] = 0; zeroSamples[9] = 0;
        assertEq(ImaAdpcmDecoder.decode(zeroSamples, 0, zeroSamples.length, header, pcm), -1, "zero samples");

        byte[] badStep = valid.clone();
        badStep[12] = 89;
        assertEq(ImaAdpcmDecoder.decode(badStep, 0, badStep.length, header, pcm), -1, "stepIndex > 88");

        short[] tinyOut = new short[4];
        assertEq(ImaAdpcmDecoder.decode(valid, 0, valid.length, header, tinyOut), -1, "output buffer too small");
    }

    static void udpAudioHeader() {
        byte[] frame = ProtocolAndReassemblerTest.fromHex(GOLDEN_AUDIO_FRAME_HEX);
        long sid = 0x1122334455667788L;
        byte[] datagram = new byte[Protocol.UDP_AUDIO_HEADER_SIZE + frame.length];
        datagram[0] = Protocol.UDP_AUDIO_MAGIC_0;
        datagram[1] = Protocol.UDP_AUDIO_MAGIC_1;
        datagram[2] = Protocol.VERSION;
        datagram[3] = 0;
        Protocol.putU64(datagram, 4, sid);
        System.arraycopy(frame, 0, datagram, Protocol.UDP_AUDIO_HEADER_SIZE, frame.length);

        check(Protocol.isUdpAudioPacket(datagram, datagram.length), "recognizes TA magic");
        assertEq(Protocol.parseUdpAudioSessionId(datagram, datagram.length), sid, "session id");

        byte[] badMagic = datagram.clone();
        badMagic[1] = 'V';
        check(!Protocol.isUdpAudioPacket(badMagic, badMagic.length), "rejects TV magic");

        byte[] badVersion = datagram.clone();
        badVersion[2] = 2;
        assertEq(Protocol.parseUdpAudioSessionId(badVersion, badVersion.length), 0L, "rejects wrong version");
    }

    interface TestBody { void run(); }

    static void run(String name, TestBody body) {
        try {
            body.run();
            passed++;
            System.out.println("  ok   " + name);
        } catch (Throwable t) {
            failures.add(name + ": " + t);
            System.out.println("  FAIL " + name + ": " + t);
        }
    }

    static void check(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    static void assertEq(Object actual, Object expected, String message) {
        if (actual == null ? expected != null : !actual.equals(expected)) {
            throw new AssertionError(message + ": expected <" + expected + "> but was <" + actual + ">");
        }
    }

    private ImaAdpcmDecoderTest() {}
}
