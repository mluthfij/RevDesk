import XCTest
@testable import RevDeskCore

final class VideoPacerTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    func testEmptyPipeAlwaysHasRoomAndAcceptsAnyFrame() {
        let pacer = VideoPacer()
        XCTAssertTrue(pacer.hasRoom(nowNs: 0))
        XCTAssertTrue(pacer.accepts(bytes: 5 * VideoPacer.hardCapBytes))
    }

    func testStopsEncodingOnceTheOldestFrameIsOlderThanTheDefaultLimit() {
        var pacer = VideoPacer()
        pacer.noteSent(seq: 1, bytes: 4_000, nowNs: 0)
        XCTAssertTrue(pacer.hasRoom(nowNs: 299 * ms))
        XCTAssertFalse(pacer.hasRoom(nowNs: 300 * ms))
    }

    func testAckFreesEveryFrameUpToTheSequenceAndMeasuresTheRoundTrip() {
        var pacer = VideoPacer()
        pacer.noteSent(seq: 1, bytes: 1_000, nowNs: 0)
        pacer.noteSent(seq: 2, bytes: 2_000, nowNs: 10 * ms)
        pacer.noteSent(seq: 3, bytes: 3_000, nowNs: 20 * ms)
        XCTAssertTrue(pacer.ack(upTo: 2, nowNs: 90 * ms))
        XCTAssertEqual(pacer.unackedFrames, 1)
        XCTAssertEqual(pacer.unackedBytes, 3_000)
        XCTAssertEqual(pacer.minRttNs, 80 * ms)
        XCTAssertEqual(pacer.maxQueueAgeNs, 180 * ms)
        XCTAssertFalse(pacer.ack(upTo: 2, nowNs: 95 * ms), "a repeated ack frees nothing")
    }

    func testFastLinkKeepsTheMinimumQueueAge() {
        var pacer = VideoPacer()
        pacer.noteSent(seq: 7, bytes: 1_000, nowNs: 0)
        pacer.ack(upTo: 7, nowNs: 5 * ms)
        XCTAssertEqual(pacer.maxQueueAgeNs, VideoPacer.minQueueAgeNs)
    }

    func testSoftCapStopsEncodingButHardCapStillAcceptsEncodedFrames() {
        var pacer = VideoPacer()
        pacer.noteSent(seq: 1, bytes: VideoPacer.softCapBytes, nowNs: 0)
        XCTAssertFalse(pacer.hasRoom(nowNs: 1 * ms))
        XCTAssertTrue(pacer.accepts(bytes: 50_000))
        XCTAssertFalse(pacer.accepts(bytes: VideoPacer.hardCapBytes))
    }

    func testAckHandlesSequenceWraparound() {
        var pacer = VideoPacer()
        pacer.noteSent(seq: UInt32.max, bytes: 100, nowNs: 0)
        pacer.noteSent(seq: 0, bytes: 100, nowNs: 1 * ms)
        pacer.noteSent(seq: 1, bytes: 100, nowNs: 2 * ms)
        pacer.ack(upTo: 0, nowNs: 10 * ms)
        XCTAssertEqual(pacer.unackedFrames, 1)
    }

    func testSlowerRouteIsNoticedAfterTwoWindows() {
        var pacer = VideoPacer()
        var seq: UInt32 = 0
        func roundTrip(at start: UInt64, rtt: UInt64) {
            seq &+= 1
            pacer.noteSent(seq: seq, bytes: 100, nowNs: start)
            pacer.ack(upTo: seq, nowNs: start + rtt)
        }
        roundTrip(at: 0, rtt: 20 * ms)
        roundTrip(at: 11_000 * ms, rtt: 200 * ms)
        XCTAssertEqual(pacer.minRttNs, 20 * ms, "the previous window still counts")
        roundTrip(at: 22_000 * ms, rtt: 200 * ms)
        XCTAssertEqual(pacer.minRttNs, 200 * ms)
    }

    func testVideoAckPayloadRoundTrips() throws {
        let payload = VideoAckPayload(frameSeq: 0xDEAD_BEEF)
        XCTAssertEqual(payload.encode(), Data([0xDE, 0xAD, 0xBE, 0xEF]))
        XCTAssertEqual(try VideoAckPayload.decode(payload.encode()), payload)
        XCTAssertEqual(ControlMessageType(rawValue: 0x21), .videoAck)
    }
}
