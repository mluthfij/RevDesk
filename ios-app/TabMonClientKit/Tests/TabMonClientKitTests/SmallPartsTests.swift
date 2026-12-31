import Foundation
import RevDeskCore
import XCTest
@testable import TabMonClientKit

final class EndpointTests: XCTestCase {
    func testPlainHostGetsDefaultPort() {
        XCTAssertEqual(Endpoint.parse("192.168.1.5"), Endpoint(host: "192.168.1.5", port: ProtocolConstants.defaultPort))
    }

    func testHostWithPort() {
        XCTAssertEqual(Endpoint.parse("mac.local:5000"), Endpoint(host: "mac.local", port: 5_000))
        XCTAssertEqual(Endpoint.parse("[fd00::1]:47910"), Endpoint(host: "fd00::1", port: 47_910))
        XCTAssertEqual(Endpoint.parse("fd00::1")?.host, "fd00::1")
    }

    func testWebSocket() {
        let e = Endpoint.parse("wss://abc.trycloudflare.com")
        XCTAssertTrue(e?.useWebSocket == true)
        XCTAssertEqual(e?.port, 443)
        XCTAssertNil(Endpoint.parse("ws://example.com"))  // plain ws only for loopback
    }

    func testUnmapIPv4() {
        XCTAssertEqual(TcpTransport.unmapIPv4("::ffff:192.168.1.2"), "192.168.1.2")
        XCTAssertEqual(TcpTransport.unmapIPv4("fe80::1"), "fe80::1")
    }
}

final class HidKeyMapTests: XCTestCase {
    func testCommonKeys() {
        XCTAssertEqual(HidKeyMap.macKeyCode(hidUsage: 0x04), 0x00)  // a
        XCTAssertEqual(HidKeyMap.macKeyCode(hidUsage: 0x1D), 0x06)  // z
        XCTAssertEqual(HidKeyMap.macKeyCode(hidUsage: 0x27), 0x1D)  // 0
        XCTAssertEqual(HidKeyMap.macKeyCode(hidUsage: 0x28), 36)    // Return
        XCTAssertEqual(HidKeyMap.macKeyCode(hidUsage: 0x52), 126)   // Up
        XCTAssertEqual(HidKeyMap.macKeyCode(hidUsage: 0xE3), 55)    // Command
        XCTAssertNil(HidKeyMap.macKeyCode(hidUsage: 0x01))
    }

    func testEveryCodeFitsTheWire() {
        for code in HidKeyMap.table.values { XCTAssertLessThanOrEqual(code, InputHardwareKeyPayload.maxKeyCode) }
    }
}

final class AudioPacketQueueTests: XCTestCase {
    private func frame(seq: UInt32, value: Int16) -> Data {
        var encoder = ImaAdpcmEncoder()
        let samples = [Int16](repeating: value, count: AudioConstants.samplesPerPacket * 2)
        return encoder.encodePacket(seq: seq, interleavedSamples: samples)!
    }

    func testPrebufferThenPlay() {
        let q = AudioPacketQueue()
        var left = [Float](repeating: 1, count: 480), right = [Float](repeating: 1, count: 480)
        XCTAssertTrue(q.enqueue(frame(seq: 1, value: 1_000)))
        q.render(frames: 480, left: &left, right: &right)
        XCTAssertEqual(left.max(), 0)  // still prebuffering
        XCTAssertTrue(q.enqueue(frame(seq: 2, value: 1_000)))
        q.render(frames: 480, left: &left, right: &right)
        XCTAssertGreaterThan(left.max() ?? 0, 0)
    }

    func testDuplicatesAndLateFramesDropped() {
        let q = AudioPacketQueue()
        XCTAssertTrue(q.enqueue(frame(seq: 5, value: 0)))
        XCTAssertFalse(q.enqueue(frame(seq: 5, value: 0)))
        XCTAssertFalse(q.enqueue(frame(seq: 4, value: 0)))
    }

    func testQueueIsBounded() {
        let q = AudioPacketQueue()
        for seq in 1...20 { q.enqueue(frame(seq: UInt32(seq), value: 0)) }
        XCTAssertLessThanOrEqual(q.queuedPackets, AudioPacketQueue.maxPackets)
    }
}

final class DisplaySettingsParityTests: XCTestCase {
    func testAppleAspectPreservationAndPresetCodable() throws {
        let ipadPro = DisplayPreset.resolveClientSize(width: 2_732, height: 2_048)
        XCTAssertEqual(ipadPro.width, 2_134)
        XCTAssertEqual(ipadPro.height, 1_600)

        let iphone = DisplayPreset.resolveClientSize(width: 1_179, height: 2_556)
        XCTAssertEqual(iphone.width, 2_556)
        XCTAssertEqual(iphone.height, 1_178)

        let encoded = try JSONEncoder().encode(DisplayPreset.matepad2200x1440)
        XCTAssertEqual(try JSONDecoder().decode(DisplayPreset.self, from: encoded), .matepad2200x1440)
        XCTAssertNoThrow(try UpdateParamsPayload(fps: 60, bitrateKbps: 12_000).validated())
    }
}
