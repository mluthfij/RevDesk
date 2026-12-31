import Foundation
import RevDeskCore
import XCTest
@testable import TabMonClientKit

final class FrameReassemblerTests: XCTestCase {
    private let session: UInt64 = 0x1122_3344_5566_7788

    private func packets(seq: UInt32, size: Int, keyframe: Bool, fill: UInt8 = 0xAB) -> [Data] {
        PacketFragmenter.fragment(frameData: Data(repeating: fill, count: size), sessionId: session,
                                  frameSeq: seq, ptsUs: UInt64(seq) * 16_666, isKeyframe: keyframe)
    }

    func testKeyframeInOrderIsReady() {
        let r = FrameReassembler()
        let parts = packets(seq: 1, size: 3_000, keyframe: true)
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(r.feed(parts[0], expectedSessionId: session, nowNs: 1), .none)
        XCTAssertEqual(r.feed(parts[1], expectedSessionId: session, nowNs: 2), .none)
        XCTAssertEqual(r.feed(parts[2], expectedSessionId: session, nowNs: 3), .frameReady)
        XCTAssertEqual(r.readyLength, 3_000)
        XCTAssertEqual(r.readySeq, 1)
        XCTAssertTrue(r.readyKeyframe)
        XCTAssertEqual(r.readyFrameData(), Data(repeating: 0xAB, count: 3_000))
        XCTAssertFalse(r.isAwaitingKeyframe)
    }

    func testOutOfOrderFragments() {
        let r = FrameReassembler()
        let parts = packets(seq: 7, size: 2_500, keyframe: true)
        XCTAssertEqual(r.feed(parts[2], expectedSessionId: session, nowNs: 1), .none)
        XCTAssertEqual(r.feed(parts[0], expectedSessionId: session, nowNs: 2), .none)
        XCTAssertEqual(r.feed(parts[1], expectedSessionId: session, nowNs: 3), .frameReady)
        XCTAssertEqual(r.readyLength, 2_500)
    }

    func testPFrameBeforeKeyframeIsIgnored() {
        let r = FrameReassembler()
        let p = packets(seq: 1, size: 100, keyframe: false)
        XCTAssertEqual(r.feed(p[0], expectedSessionId: session, nowNs: 1), .ignoredAwaitingKeyframe)
        XCTAssertTrue(r.isAwaitingKeyframe)
    }

    func testIncompleteFrameIsDroppedWhenNewerStarts() {
        let r = FrameReassembler()
        _ = r.feed(packets(seq: 1, size: 100, keyframe: true)[0], expectedSessionId: session, nowNs: 1)
        let second = packets(seq: 2, size: 3_000, keyframe: false)
        XCTAssertEqual(r.feed(second[0], expectedSessionId: session, nowNs: 2), .none)
        let third = packets(seq: 3, size: 100, keyframe: false)
        XCTAssertEqual(r.feed(third[0], expectedSessionId: session, nowNs: 3), .gapDetected)
        XCTAssertTrue(r.needsIdr)
        XCTAssertTrue(r.isAwaitingKeyframe)
        r.clearNeedsIdr()
        XCTAssertEqual(r.feed(packets(seq: 4, size: 100, keyframe: true)[0], expectedSessionId: session, nowNs: 4), .frameReady)
    }

    func testWrongSessionAndStale() {
        let r = FrameReassembler()
        XCTAssertEqual(r.feed(packets(seq: 5, size: 100, keyframe: true)[0], expectedSessionId: 1, nowNs: 1), .wrongSession)
        XCTAssertEqual(r.feed(packets(seq: 5, size: 100, keyframe: true)[0], expectedSessionId: session, nowNs: 1), .frameReady)
        XCTAssertEqual(r.feed(packets(seq: 4, size: 100, keyframe: true)[0], expectedSessionId: session, nowNs: 2), .stale)
        XCTAssertEqual(r.feed(packets(seq: 5, size: 100, keyframe: true)[0], expectedSessionId: session, nowNs: 2), .stale)
    }

    func testInvalidDatagrams() {
        let r = FrameReassembler()
        XCTAssertEqual(r.feed(Data([0x54, 0x56, 0x01]), expectedSessionId: session, nowNs: 1), .invalid)
        var short = packets(seq: 1, size: 3_000, keyframe: true)[0]
        short.removeLast()  // a fragment that is not the last must be full
        XCTAssertEqual(r.feed(short, expectedSessionId: session, nowNs: 1), .invalid)
    }

    func testTimeoutDropsStalledFrame() {
        let r = FrameReassembler()
        _ = r.feed(packets(seq: 1, size: 3_000, keyframe: true)[0], expectedSessionId: session, nowNs: 1_000)
        XCTAssertFalse(r.checkTimeout(nowNs: 1_000 + FrameReassembler.inactivityTimeoutNs))
        XCTAssertTrue(r.checkTimeout(nowNs: 1_001 + FrameReassembler.inactivityTimeoutNs))
        XCTAssertTrue(r.needsIdr)
    }

    func testWholeFrameMissingIsAGap() {
        let r = FrameReassembler()
        XCTAssertEqual(r.feed(packets(seq: 1, size: 100, keyframe: true)[0], expectedSessionId: session, nowNs: 1), .frameReady)
        XCTAssertEqual(r.feed(packets(seq: 3, size: 100, keyframe: false)[0], expectedSessionId: session, nowNs: 2), .gapDetected)
    }

    func testSeqDiffWraps() {
        XCTAssertEqual(FrameReassembler.seqDiff(0, UInt32.max), 1)
        XCTAssertEqual(FrameReassembler.seqDiff(UInt32.max, 0), -1)
    }
}
