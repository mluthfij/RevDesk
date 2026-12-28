import XCTest
@testable import RevDeskCore

final class MicFrameCodecTests: XCTestCase {
    /// Shared with android-app MicCaptureTest: the tablet's encoder must produce these exact bytes.
    static let goldenSamples: [Int16] = [0, 1_000, 2_500, 4_000, 3_000, 1_000, -1_000, -3_000, -2_000]

    func testGoldenVector() throws {
        var encoder = MicFrameCodec.Encoder()
        let frame = try XCTUnwrap(encoder.encode(seq: 7, samples: Self.goldenSamples))
        XCTAssertEqual(frame.count, MicFrameCodec.frameByteSize(sampleCount: 9))
        XCTAssertEqual(frame.hex, "00000007" + "3e80" + "01" + "00" + "0009"  // seq, 16000, mono, flags, 9 samples
                       + "0000" + "00" + "00"                                  // predictor, stepIndex, reserved
                       + "707777ff09")                                         // low nibble first, last one padded
        let decoded = try MicFrameCodec.decode(frame)
        XCTAssertEqual(decoded.seq, 7)
        XCTAssertEqual(decoded.samples.count, 9)
    }

    func testRoundTripTracksASine() throws {
        var encoder = MicFrameCodec.Encoder()
        var samples = [Int16]()
        for i in 0..<MicFrameCodec.samplesPerFrame * 5 {
            samples.append(Int16(8_000 * sin(Double(i) * 2 * .pi * 440 / 16_000)))
        }
        var decoded = [Int16]()
        for f in 0..<5 {
            let chunk = Array(samples[f * 320..<(f + 1) * 320])
            let frame = try XCTUnwrap(encoder.encode(seq: UInt32(f), samples: chunk))
            XCTAssertEqual(frame.count, 14 + 160)
            decoded += try MicFrameCodec.decode(frame).samples
        }
        // After the codec settles, the error stays small compared to the signal.
        let tail = 320..<samples.count
        let err = tail.map { abs(Int(samples[$0]) - Int(decoded[$0])) }.max() ?? 0
        XCTAssertLessThan(err, 1_500)
    }

    func testRejectsMalformedFrames() throws {
        var encoder = MicFrameCodec.Encoder()
        let valid = try XCTUnwrap(encoder.encode(seq: 1, samples: [1, 2, 3]))
        XCTAssertNoThrow(try MicFrameCodec.decode(valid))
        XCTAssertThrowsError(try MicFrameCodec.decode(valid.dropLast()))
        XCTAssertThrowsError(try MicFrameCodec.decode(valid + Data([0])))
        var stereo = valid
        stereo[6] = 2
        XCTAssertThrowsError(try MicFrameCodec.decode(stereo))
        var badRate = valid
        badRate[4] = 0xBB; badRate[5] = 0x80
        XCTAssertThrowsError(try MicFrameCodec.decode(badRate))
        XCTAssertNil(encoder.encode(seq: 2, samples: []))
    }

    func testMicMessagesAndCapability() throws {
        XCTAssertEqual(ClientCapabilities.microphone.rawValue, 0x80)
        XCTAssertEqual(ControlMessageType.micRequest.rawValue, 0x1E)
        XCTAssertEqual(ControlMessageType.micFrame.rawValue, 0x1F)
        XCTAssertEqual(ControlMessageType.micStatus.rawValue, 0x20)
        XCTAssertEqual(MicRequestPayload(enabled: true).encode(), Data([1]))
        XCTAssertEqual(try MicRequestPayload.decode(Data([0])), MicRequestPayload(enabled: false))
        XCTAssertThrowsError(try MicRequestPayload.decode(Data([2])))
        XCTAssertEqual(try MicStatusPayload.decode(Data([2])).state, .denied)
        XCTAssertEqual(MicState(wire: 9), .unavailable)
        let hello = HelloPayload(udpPort: 1, width: 2, height: 3, fps: 60, bitrateKbps: 2_500, transport: .tcp,
                                 capabilities: [.touchInput, .microphone])
        XCTAssertEqual(try HelloPayload.decode(hello.encode()).capabilities, [.touchInput, .microphone])
    }
}
