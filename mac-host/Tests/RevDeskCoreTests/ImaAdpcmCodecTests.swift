import XCTest
@testable import RevDeskCore

final class ImaAdpcmCodecTests: XCTestCase {
    func testSineWaveRoundTripPreservesSignalShape() throws {
        let frames = AudioConstants.samplesPerPacket
        var interleaved = [Int16](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let t = Double(i) / Double(AudioConstants.sampleRate)
            interleaved[i * 2] = Int16((sin(2 * .pi * 440 * t) * 16_000).rounded())
            interleaved[i * 2 + 1] = Int16((sin(2 * .pi * 880 * t) * 12_000).rounded())
        }

        var encoder = ImaAdpcmEncoder()
        let packet = try XCTUnwrap(encoder.encodePacket(seq: 7, interleavedSamples: interleaved))
        XCTAssertEqual(packet.count, AudioConstants.frameByteSize(sampleCount: frames))
        XCTAssertEqual(AudioConstants.udpPacketSize(sampleCount: frames), 990)
        XCTAssertLessThanOrEqual(AudioConstants.udpPacketSize(sampleCount: frames), ProtocolConstants.maxUdpDatagram)

        let decoded = try ImaAdpcmCodec.decodeFrame(packet)
        XCTAssertEqual(decoded.header.seq, 7)
        XCTAssertEqual(decoded.header.sampleRate, UInt16(AudioConstants.sampleRate))
        XCTAssertEqual(decoded.header.channels, 2)
        XCTAssertEqual(decoded.header.sampleCount, UInt16(frames))
        XCTAssertEqual(decoded.samples.count, interleaved.count)

        var maxErrL = 0
        var maxErrR = 0
        var signalEnergy = 0.0
        var noiseEnergy = 0.0
        for i in 0..<frames {
            let errL = Int(decoded.samples[i * 2]) - Int(interleaved[i * 2])
            let errR = Int(decoded.samples[i * 2 + 1]) - Int(interleaved[i * 2 + 1])
            // Measure peak error after the cold-start ramp (stepIndex starts at 0).
            if i >= 48 {
                maxErrL = max(maxErrL, abs(errL))
                maxErrR = max(maxErrR, abs(errR))
            }
            signalEnergy += Double(interleaved[i * 2]) * Double(interleaved[i * 2])
            noiseEnergy += Double(errL) * Double(errL)
        }
        let snrDb = 10 * log10(signalEnergy / max(noiseEnergy, 1.0))
        XCTAssertGreaterThan(snrDb, 28.0, "IMA-ADPCM 440 Hz SNR should be clean, got \(snrDb) dB")
        XCTAssertLessThan(maxErrL, 500)
        XCTAssertLessThan(maxErrR, 800)
    }

    func testLeftAndRightChannelsStayIndependent() throws {
        let frames = 16
        var interleaved = [Int16](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            interleaved[i * 2] = 10_000  // Left loud
            interleaved[i * 2 + 1] = 0   // Right silent
        }
        var encoder = ImaAdpcmEncoder()
        let packet = try XCTUnwrap(encoder.encodePacket(seq: 1, interleavedSamples: interleaved))
        let decoded = try ImaAdpcmCodec.decodeFrame(packet)
        XCTAssertGreaterThan(decoded.samples[frames * 2 - 2], 5_000)
        for i in 0..<frames {
            XCTAssertEqual(decoded.samples[i * 2 + 1], 0, "right channel leaked at frame \(i)")
        }
    }

    func testExtremeValuesClampWithoutOverflow() throws {
        let interleaved: [Int16] = [.min, .max, .max, .min, .min, .max, .max, .min, 0, 0, .min, .max]
        var encoder = ImaAdpcmEncoder()
        let packet = try XCTUnwrap(encoder.encodePacket(seq: 0, interleavedSamples: interleaved))
        let decoded = try ImaAdpcmCodec.decodeFrame(packet)
        XCTAssertEqual(decoded.samples.count, interleaved.count)
        XCTAssertGreaterThan(decoded.samples[2], 0)
        XCTAssertLessThan(decoded.samples[3], 0)
    }

    func testDigitalSilenceIsSkipped() {
        let silent = [Int16](repeating: 0, count: AudioConstants.samplesPerPacket * 2)
        XCTAssertTrue(ImaAdpcmCodec.isAllZero(silent))
        var encoder = ImaAdpcmEncoder()
        XCTAssertNil(encoder.encodePacketIfNonSilent(seq: 1, interleavedSamples: silent))
    }

    func testGoldenVectorForCrossPlatformParity() throws {
        // 8 stereo frames; printed once if needed and pinned identically in ImaAdpcmDecoderTest.java.
        let samples: [Int16] = [
            0, 0,
            1_000, -1_000,
            2_500, -2_000,
            4_000, -1_500,
            3_000, 0,
            1_000, 1_500,
            -1_000, 3_000,
            -3_000, 2_000,
        ]
        var encoder = ImaAdpcmEncoder()
        let frame = try XCTUnwrap(encoder.encodePacket(seq: 0x0102_0304, interleavedSamples: samples))
        let expectedHex =
            "01020304" + "bb80" + "02" + "00" + "0008"  // seq, 48000, 2ch, flags, 8 frames
            + "00000000" + "00000000"                   // L(pred=0,idx=0,0), R(pred=0,idx=0,0)
            + "00f7f7f757777f7f"                        // exact DVI/IMA-ADPCM output
        let decoded = try ImaAdpcmCodec.decodeFrame(frame)
        XCTAssertEqual(frame.count, 10 + 8 + 8)
        XCTAssertEqual(decoded.samples.count, 16)
        XCTAssertEqual(frame.hex, expectedHex)
    }

    func testDecodeRejectsMalformedFrames() {
        var encoder = ImaAdpcmEncoder()
        let valid = encoder.encodePacket(seq: 1, interleavedSamples: [100, -100, 200, -200])!
        XCTAssertThrowsError(try ImaAdpcmCodec.decodeFrame(valid.dropLast()))
        XCTAssertThrowsError(try ImaAdpcmCodec.decodeFrame(valid + Data([0])))

        var badRate = valid; badRate[4] = 0x5D; badRate[5] = 0xC0  // 24000 != 48000
        XCTAssertThrowsError(try ImaAdpcmCodec.decodeFrame(badRate))

        var badChannels = valid; badChannels[6] = 1
        XCTAssertThrowsError(try ImaAdpcmCodec.decodeFrame(badChannels))

        var zeroCount = valid; zeroCount[8] = 0; zeroCount[9] = 0
        XCTAssertThrowsError(try ImaAdpcmCodec.decodeFrame(zeroCount))

        var hugeCount = valid; hugeCount[8] = 0x04; hugeCount[9] = 0x01  // 1025
        XCTAssertThrowsError(try ImaAdpcmCodec.decodeFrame(hugeCount))

        var badStep = valid; badStep[12] = 89  // L stepIndex > 88
        XCTAssertThrowsError(try ImaAdpcmCodec.decodeFrame(badStep))
    }

    func testUdpAudioDatagramWrapAndUnwrap() throws {
        var encoder = ImaAdpcmEncoder()
        let frame = try XCTUnwrap(encoder.encodePacket(seq: 99, interleavedSamples: [500, -500, 1000, -1000]))
        let datagram = ImaAdpcmCodec.wrapUdp(frame: frame, sessionId: 0x1122_3344_5566_7788)
        XCTAssertEqual(datagram.count, AudioConstants.udpHeaderSize + frame.count)
        XCTAssertEqual(datagram[0], 0x54)  // 'T'
        XCTAssertEqual(datagram[1], 0x41)  // 'A'

        let unwrapped = try XCTUnwrap(ImaAdpcmCodec.unwrapUdp(datagram, expectedSessionId: 0x1122_3344_5566_7788))
        XCTAssertEqual(unwrapped, frame)
        XCTAssertNil(ImaAdpcmCodec.unwrapUdp(datagram, expectedSessionId: 0x99))

        var badMagic = datagram; badMagic[1] = 0x56  // 'V'
        XCTAssertNil(ImaAdpcmCodec.unwrapUdp(badMagic, expectedSessionId: 0x1122_3344_5566_7788))

        var badVersion = datagram; badVersion[2] = 0x02
        XCTAssertNil(ImaAdpcmCodec.unwrapUdp(badVersion, expectedSessionId: 0x1122_3344_5566_7788))
    }
}
