import XCTest
@testable import RevDeskCore

final class AnnexBConverterTests: XCTestCase {
    private func avcc(_ nals: [[UInt8]], lengthSize: Int = 4) -> Data {
        var data = Data()
        for nal in nals {
            let length = nal.count
            for shift in stride(from: (lengthSize - 1) * 8, through: 0, by: -8) {
                data.append(UInt8((length >> shift) & 0xFF))
            }
            data.append(contentsOf: nal)
        }
        return data
    }

    func testSingleNalGetsStartCode() {
        let annexB = AnnexBConverter.avccToAnnexB(
            sampleBufferData: avcc([[0x65, 0x88, 0x84]]), nalLengthSize: 4, prependSpsPps: nil)
        XCTAssertEqual(Array(annexB), [0, 0, 0, 1, 0x65, 0x88, 0x84])
    }

    func testMultipleNalsAndShortLengthPrefix() {
        let annexB = AnnexBConverter.avccToAnnexB(
            sampleBufferData: avcc([[0x41, 0x01], [0x41, 0x02, 0x03]], lengthSize: 2), nalLengthSize: 2, prependSpsPps: nil)
        XCTAssertEqual(Array(annexB), [0, 0, 0, 1, 0x41, 0x01, 0, 0, 0, 1, 0x41, 0x02, 0x03])
    }

    func testSeiAndAccessUnitDelimitersAreDropped() {
        let annexB = AnnexBConverter.avccToAnnexB(
            sampleBufferData: avcc([[0x09, 0xF0], [0x06, 0x05, 0x01], [0x65, 0xAA]]), nalLengthSize: 4, prependSpsPps: nil)
        XCTAssertEqual(Array(annexB), [0, 0, 0, 1, 0x65, 0xAA])
    }

    func testKeyframePrependsParameterSets() {
        let sps = Data([0x67, 0x42, 0xC0, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let annexB = AnnexBConverter.avccToAnnexB(
            sampleBufferData: avcc([[0x65, 0x01]]), nalLengthSize: 4, prependSpsPps: (sps, pps))
        XCTAssertEqual(
            Array(annexB),
            [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80, 0, 0, 0, 1, 0x65, 0x01])
    }

    func testTruncatedOrInvalidInputYieldsEmptyWithoutCrashing() {
        var truncated = avcc([[0x65, 0x01, 0x02, 0x03]])
        truncated.removeLast()
        XCTAssertTrue(AnnexBConverter.avccToAnnexB(sampleBufferData: truncated, nalLengthSize: 4, prependSpsPps: nil).isEmpty)
        XCTAssertTrue(AnnexBConverter.avccToAnnexB(sampleBufferData: Data([0, 0]), nalLengthSize: 4, prependSpsPps: nil).isEmpty)
        XCTAssertTrue(AnnexBConverter.avccToAnnexB(sampleBufferData: avcc([[0x65]]), nalLengthSize: 3, prependSpsPps: nil).isEmpty)
        XCTAssertTrue(AnnexBConverter.avccToAnnexB(sampleBufferData: avcc([[]]), nalLengthSize: 4, prependSpsPps: nil).isEmpty)
    }

    func testWorksOnSlicesWithNonZeroStartIndex() {
        var buffer = Data([0xFF, 0xFF])
        buffer.append(avcc([[0x41, 0x07]]))
        let slice = buffer.dropFirst(2)
        XCTAssertEqual(Array(AnnexBConverter.avccToAnnexB(sampleBufferData: slice, nalLengthSize: 4, prependSpsPps: nil)),
                       [0, 0, 0, 1, 0x41, 0x07])
    }

    func testSplittingAnnexBHandlesThreeAndFourByteStartCodes() {
        let stream = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xCE, 0, 0, 0, 1, 0x65, 0x00, 0x01])
        let nals = AnnexBConverter.nalUnits(fromAnnexB: stream)
        XCTAssertEqual(nals.map { Array($0) }, [[0x67, 0x42], [0x68, 0xCE], [0x65, 0x00, 0x01]])
        XCTAssertEqual(nals.map(AnnexBConverter.nalType), [7, 8, 5])
    }
}

final class H264SpsRewriterTests: XCTestCase {
    /// Builds an SPS NAL (with emulation prevention) using the same bit writer the rewriter uses.
    private func makeSps(
        profile: UInt32 = 66, widthMbs: UInt32 = 80, heightMapUnits: UInt32 = 50, maxRefFrames: UInt32 = 1,
        crop: (UInt32, UInt32, UInt32, UInt32)? = nil, vui: ((inout BitWriter) -> Void)? = nil
    ) -> Data {
        var w = BitWriter()
        w.u(8, profile)
        w.u(8, 0xC0)  // constraint_set0/1 (constrained baseline)
        w.u(8, 31)  // level 3.1
        w.ue(0)  // sps id
        if profile == 100 {
            w.ue(1)  // chroma 4:2:0
            w.ue(0)
            w.ue(0)
            w.u(1, 0)
            w.u(1, 0)  // no scaling matrix
        }
        w.ue(0)  // log2_max_frame_num_minus4
        w.ue(2)  // poc type 2
        w.ue(maxRefFrames)
        w.u(1, 0)
        w.ue(widthMbs - 1)
        w.ue(heightMapUnits - 1)
        w.u(1, 1)  // frame_mbs_only
        w.u(1, 1)  // direct_8x8
        if let crop {
            w.u(1, 1)
            w.ue(crop.0)
            w.ue(crop.1)
            w.ue(crop.2)
            w.ue(crop.3)
        } else {
            w.u(1, 0)
        }
        if let vui {
            w.u(1, 1)
            vui(&w)
        } else {
            w.u(1, 0)
        }
        w.trailingBits()
        return Data([0x67]) + H264Bitstream.addEmulationPrevention(w.bytes)
    }

    func testAddsBitstreamRestrictionWhenVuiIsMissing() throws {
        let original = makeSps()
        let before = try XCTUnwrap(H264SpsRewriter.parse(original))
        XCTAssertNil(before.bitstreamRestriction)
        XCTAssertEqual(before.width, 1280)
        XCTAssertEqual(before.height, 800)

        let rewritten = try XCTUnwrap(H264SpsRewriter.withLowLatencyVui(original))
        XCTAssertEqual(rewritten.first, 0x67)
        let after = try XCTUnwrap(H264SpsRewriter.parse(rewritten))
        XCTAssertEqual(after.width, 1280)
        XCTAssertEqual(after.height, 800)
        XCTAssertEqual(after.profileIdc, 66)
        XCTAssertEqual(after.maxNumRefFrames, 1)
        XCTAssertEqual(after.bitstreamRestriction?.maxNumReorderFrames, 0)
        XCTAssertEqual(after.bitstreamRestriction?.maxDecFrameBuffering, 1)
    }

    func testPreservesExistingVuiFieldsAndOverridesBuffering() throws {
        let original = makeSps(maxRefFrames: 2) { w in
            w.u(1, 0)  // aspect_ratio_info
            w.u(1, 0)  // overscan
            w.u(1, 1)  // video_signal_type
            w.u(3, 5)
            w.u(1, 0)  // limited range
            w.u(1, 1)  // colour description
            w.u(8, 6)
            w.u(8, 6)
            w.u(8, 6)  // BT.601
            w.u(1, 0)  // chroma loc
            w.u(1, 1)  // timing info
            w.u(32, 1)
            w.u(32, 120)
            w.u(1, 0)
            w.u(1, 1)  // nal hrd
            w.ue(0)  // cpb_cnt_minus1
            w.u(4, 0)
            w.u(4, 0)
            w.ue(2_499)
            w.ue(4_999)
            w.u(1, 0)
            w.u(5, 23)
            w.u(5, 23)
            w.u(5, 23)
            w.u(5, 24)
            w.u(1, 0)  // vcl hrd
            w.u(1, 1)  // low_delay_hrd
            w.u(1, 0)  // pic_struct
            w.u(1, 1)  // bitstream_restriction
            w.u(1, 1)
            w.ue(0)
            w.ue(0)
            w.ue(11)
            w.ue(11)
            w.ue(2)  // num_reorder_frames = 2
            w.ue(4)  // max_dec_frame_buffering = 4
        }
        let before = try XCTUnwrap(H264SpsRewriter.parse(original))
        XCTAssertEqual(before.bitstreamRestriction?.maxNumReorderFrames, 2)
        XCTAssertEqual(before.timingInfo?.timeScale, 120)
        XCTAssertEqual(before.colourMatrix, 6)

        let after = try XCTUnwrap(H264SpsRewriter.parse(XCTUnwrap(H264SpsRewriter.withLowLatencyVui(original))))
        XCTAssertEqual(after.bitstreamRestriction?.maxNumReorderFrames, 0)
        XCTAssertEqual(after.bitstreamRestriction?.maxDecFrameBuffering, 2, "must stay >= max_num_ref_frames")
        XCTAssertEqual(after.timingInfo?.timeScale, 120, "untouched VUI fields survive")
        XCTAssertEqual(after.colourMatrix, 6)
        XCTAssertEqual(after.width, 1280)
    }

    func testHighProfileWithCroppingKeepsDimensions() throws {
        let original = makeSps(profile: 100, widthMbs: 120, heightMapUnits: 68, crop: (0, 0, 0, 4))
        let after = try XCTUnwrap(H264SpsRewriter.parse(XCTUnwrap(H264SpsRewriter.withLowLatencyVui(original))))
        XCTAssertEqual(after.width, 1920)
        XCTAssertEqual(after.height, 1080)
        XCTAssertEqual(after.profileIdc, 100)
    }

    /// SPS produced by VideoToolbox on an M1 Pro (low-latency RC, 1 reference frame) after our
    /// rewrite; ffprobe decodes the stream with has_b_frames=0.
    func testRealVideoToolboxSpsParses() throws {
        let sps = Data(hex: "2742c028898a4028032d3506010607840215")
        let info = try XCTUnwrap(H264SpsRewriter.parse(sps))
        XCTAssertEqual(info.profileIdc, 66)
        XCTAssertEqual(info.levelIdc, 40)
        XCTAssertEqual(info.width, 1280)
        XCTAssertEqual(info.height, 800)
        XCTAssertEqual(info.maxNumRefFrames, 1)
        XCTAssertEqual(info.colourMatrix, 6, "BT.601")
        XCTAssertEqual(info.bitstreamRestriction?.maxNumReorderFrames, 0)
        XCTAssertEqual(info.bitstreamRestriction?.maxDecFrameBuffering, 1)
        XCTAssertEqual(H264SpsRewriter.withLowLatencyVui(sps), sps, "already low-latency: rewrite is a no-op")
    }

    func testRewriteIsIdempotent() throws {
        let once = try XCTUnwrap(H264SpsRewriter.withLowLatencyVui(makeSps()))
        let twice = try XCTUnwrap(H264SpsRewriter.withLowLatencyVui(once))
        XCTAssertEqual(once, twice)
    }

    func testUnsupportedOrBrokenInputReturnsNil() {
        var w = BitWriter()
        w.u(8, 100)
        w.u(8, 0)
        w.u(8, 40)
        w.ue(0)
        w.ue(1)
        w.ue(0)
        w.ue(0)
        w.u(1, 0)
        w.u(1, 1)  // seq_scaling_matrix_present: not supported, leave SPS alone
        w.trailingBits()
        XCTAssertNil(H264SpsRewriter.withLowLatencyVui(Data([0x67]) + Data(w.bytes)))
        XCTAssertNil(H264SpsRewriter.withLowLatencyVui(Data([0x68, 0xCE])), "not an SPS")
        XCTAssertNil(H264SpsRewriter.withLowLatencyVui(makeSps().prefix(5)), "truncated")
        XCTAssertNil(H264SpsRewriter.withLowLatencyVui(Data()))
    }

    func testEmulationPreventionRoundTrip() {
        let rbsp: [UInt8] = [0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x7F]
        let ebsp = H264Bitstream.addEmulationPrevention(rbsp)
        XCTAssertEqual(ebsp, [0x00, 0x00, 0x03, 0x01, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x03, 0x7F])
        XCTAssertEqual(H264Bitstream.removeEmulationPrevention(ebsp), rbsp)
    }

    func testExpGolombRoundTrip() throws {
        var w = BitWriter()
        let unsigned: [UInt32] = [0, 1, 2, 3, 7, 254, 255, 65_535, 1_000_000]
        let signed: [Int32] = [0, 1, -1, 2, -2, 1_000, -1_000]
        unsigned.forEach { w.ue($0) }
        signed.forEach { w.se($0) }
        w.trailingBits()
        var r = BitReader(w.bytes)
        for value in unsigned { XCTAssertEqual(try r.ue(), value) }
        for value in signed { XCTAssertEqual(try r.se(), value) }
    }
}
