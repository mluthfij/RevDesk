import XCTest
@testable import TabMonCore

/// Shared byte-exact vectors. The Java client test (android-app) asserts the very same bytes,
/// which is what keeps the Swift host and the Android client wire-compatible.
enum Vectors {
    static let pingFrameHex = "544d0109000000080102030405060708"
    static let helloPayloadHex = "c350" + "0500" + "0320" + "3c" + "09c4" + "00"
    static let authOkPayloadHex = "112233445566778805000320" + "3c00"
    static let udpHeaderHex = "54560103" + "1122334455667788" + "0a0b0c0d" + "0001" + "0002" + "0000000000bc614e"
    static let proofPin123456Hex = "ff8c15304ce699eeaf1c5c3b775441befa89eb67e7f8b84a5f86b69b2d38f92a"
    static let nonce0to31 = Data((0..<32).map { UInt8($0) })
}

extension Data {
    init(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

final class ControlFrameTests: XCTestCase {
    func testPingFrameMatchesSharedVector() {
        let frame = ControlFrame(type: .ping, payload: PingPayload(timestampMs: 0x0102_0304_0506_0708).encode())
        XCTAssertEqual(frame.encode().hex, Vectors.pingFrameHex)
    }

    func testRoundTripAndBytesConsumed() throws {
        var stream = ControlFrame(type: .requestIdr, payload: RequestIdrPayload(lastGoodSeq: 42).encode()).encode()
        stream.append(ControlFrame(type: .disconnect, payload: Data()).encode())

        let first = try XCTUnwrap(ControlFrame.decode(from: stream))
        XCTAssertEqual(first.frame.type, .requestIdr)
        XCTAssertEqual(try RequestIdrPayload.decode(first.frame.payload).lastGoodSeq, 42)
        XCTAssertEqual(first.bytesConsumed, 12)

        let rest = stream.dropFirst(first.bytesConsumed)  // non-zero startIndex slice on purpose
        let second = try XCTUnwrap(ControlFrame.decode(from: rest))
        XCTAssertEqual(second.frame.type, .disconnect)
        XCTAssertEqual(second.bytesConsumed, 8)
    }

    func testPartialBufferReturnsNil() throws {
        let full = ControlFrame(type: .ping, payload: PingPayload(timestampMs: 7).encode()).encode()
        for cut in 0..<full.count {
            XCTAssertNil(try ControlFrame.decode(from: full.prefix(cut)), "cut=\(cut)")
        }
    }

    func testInvalidMagicThrows() {
        var bytes = ControlFrame(type: .ping, payload: PingPayload(timestampMs: 1).encode()).encode()
        bytes[0] = 0x00
        XCTAssertThrowsError(try ControlFrame.decode(from: bytes))
    }

    func testWrongVersionThrows() {
        var bytes = ControlFrame(type: .ping, payload: PingPayload(timestampMs: 1).encode()).encode()
        bytes[2] = 0x02
        XCTAssertThrowsError(try ControlFrame.decode(from: bytes))
    }

    func testOversizedLengthThrowsBeforeBuffering() {
        // Header only, claiming 65_537 bytes: must be rejected without waiting for the payload.
        var w = ByteWriter()
        w.bytes(ProtocolConstants.tcpMagic)
        w.u8(ProtocolConstants.version)
        w.u8(ControlMessageType.ping.rawValue)
        w.u32(UInt32(ProtocolConstants.maxTcpPayload + 1))
        XCTAssertThrowsError(try ControlFrame.decode(from: w.data))
    }

    func testVideoFramesMayExceedControlLimitButAreStillBounded() throws {
        var w = ByteWriter()
        w.bytes(ProtocolConstants.tcpMagic)
        w.u8(ProtocolConstants.version)
        w.u8(ControlMessageType.tcpVideoFrame.rawValue)
        w.u32(UInt32(ProtocolConstants.maxTcpPayload + 1))
        XCTAssertNil(try ControlFrame.decode(from: w.data))  // allowed, just incomplete

        var w2 = ByteWriter()
        w2.bytes(ProtocolConstants.tcpMagic)
        w2.u8(ProtocolConstants.version)
        w2.u8(ControlMessageType.tcpVideoFrame.rawValue)
        w2.u32(UInt32(ProtocolConstants.maxTcpVideoPayload + 1))
        XCTAssertThrowsError(try ControlFrame.decode(from: w2.data))
    }

    func testUnknownMessageTypeThrows() {
        var bytes = ControlFrame(type: .ping, payload: PingPayload(timestampMs: 1).encode()).encode()
        bytes[3] = 0x7F
        XCTAssertThrowsError(try ControlFrame.decode(from: bytes))
    }
}

final class PayloadTests: XCTestCase {
    func testHelloMatchesSharedVector() throws {
        let hello = HelloPayload(udpPort: 50_000, width: 1280, height: 800, fps: 60, bitrateKbps: 2_500, transport: .udp)
        XCTAssertEqual(hello.encode().hex, Vectors.helloPayloadHex)
        XCTAssertEqual(try HelloPayload.decode(hello.encode()), hello)
        XCTAssertThrowsError(try HelloPayload.decode(Data([0xC3, 0x50])))
    }

    func testAuthOkMatchesSharedVector() throws {
        let ok = AuthOkPayload(sessionId: 0x1122_3344_5566_7788, width: 1280, height: 800, fps: 60, transport: .udp)
        XCTAssertEqual(ok.encode().hex, Vectors.authOkPayloadHex)
        XCTAssertEqual(try AuthOkPayload.decode(ok.encode()), ok)
    }

    func testVideoConfigRoundTripAndTruncation() throws {
        let config = VideoConfigPayload(sps: Data([0x67, 0x42, 0xC0, 0x1F]), pps: Data([0x68, 0xCE, 0x3C, 0x80]))
        let encoded = config.encode()
        XCTAssertEqual(encoded.hex, "0004" + "6742c01f" + "0004" + "68ce3c80")
        XCTAssertEqual(try VideoConfigPayload.decode(encoded), config)
        XCTAssertThrowsError(try VideoConfigPayload.decode(encoded.dropLast()))
    }

    func testUpdateParamsValidation() throws {
        XCTAssertNoThrow(try UpdateParamsPayload.decode(UpdateParamsPayload(fps: 30, bitrateKbps: 1_500).encode()).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 45, bitrateKbps: 2_500).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 60, bitrateKbps: 999).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 60, bitrateKbps: 6_001).validated())
    }

    func testTcpVideoFrameHeaderRoundTrip() throws {
        let header = TcpVideoFrameHeader(frameSeq: 9, flags: [.keyframe, .endOfFrame], ptsUs: 123)
        var payload = header.encode()
        payload.append(contentsOf: [0, 0, 0, 1, 0x65])
        let (decoded, body) = try TcpVideoFrameHeader.decode(payload)
        XCTAssertEqual(decoded, header)
        XCTAssertEqual(Array(body), [0, 0, 0, 1, 0x65])
    }
}

final class UdpFragmentationTests: XCTestCase {
    func testUdpHeaderMatchesSharedVector() throws {
        let header = UdpVideoHeader(
            flags: [.keyframe, .endOfFrame], sessionId: 0x1122_3344_5566_7788,
            frameSeq: 0x0A0B_0C0D, fragIdx: 1, fragCount: 2, ptsUs: 12_345_678)
        var data = Data()
        header.encode(into: &data)
        XCTAssertEqual(data.count, ProtocolConstants.udpHeaderSize)
        XCTAssertEqual(data.hex, Vectors.udpHeaderHex)
        XCTAssertEqual(UdpVideoHeader.decode(from: data), header)
    }

    func testUdpHeaderRejectsCorruptValues() {
        let good = UdpVideoHeader(flags: [], sessionId: 1, frameSeq: 1, fragIdx: 0, fragCount: 1, ptsUs: 0)
        var data = Data()
        good.encode(into: &data)
        data.append(0xAA)

        var badMagic = data; badMagic[1] = 0x00
        XCTAssertNil(UdpVideoHeader.decode(from: badMagic))

        var zeroCount = data; zeroCount[18] = 0; zeroCount[19] = 0
        XCTAssertNil(UdpVideoHeader.decode(from: zeroCount))

        var idxPastCount = data; idxPastCount[16] = 0; idxPastCount[17] = 1  // idx 1 of count 1
        XCTAssertNil(UdpVideoHeader.decode(from: idxPastCount))

        var tooMany = data
        tooMany[18] = UInt8((ProtocolConstants.maxFragments + 1) >> 8)
        tooMany[19] = UInt8((ProtocolConstants.maxFragments + 1) & 0xFF)
        XCTAssertNil(UdpVideoHeader.decode(from: tooMany))

        XCTAssertNil(UdpVideoHeader.decode(from: data.prefix(27)))
    }

    private func fragments(_ size: Int, keyframe: Bool = false) -> [Data] {
        PacketFragmenter.fragment(
            frameData: Data(repeating: 0xAB, count: size), sessionId: 5, frameSeq: 77, ptsUs: 1, isKeyframe: keyframe)
    }

    func testOneByteFrame() throws {
        let packets = fragments(1)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets[0].count, 29)
        let header = try XCTUnwrap(UdpVideoHeader.decode(from: packets[0]))
        XCTAssertEqual(header.fragCount, 1)
        XCTAssertTrue(header.flags.contains(.endOfFrame))
        XCTAssertFalse(header.flags.contains(.keyframe))
    }

    func testExactlyOnePayloadFitsInOneDatagram() {
        let packets = fragments(ProtocolConstants.maxUdpPayload)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets[0].count, ProtocolConstants.maxUdpDatagram)
    }

    func testOneByteOverSplitsAndFlagsAreCorrect() throws {
        let packets = fragments(ProtocolConstants.maxUdpPayload + 1, keyframe: true)
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(packets[0].count, ProtocolConstants.maxUdpDatagram)
        XCTAssertEqual(packets[1].count, ProtocolConstants.udpHeaderSize + 1)
        for (i, packet) in packets.enumerated() {
            XCTAssertLessThanOrEqual(packet.count, ProtocolConstants.maxUdpDatagram)
            let header = try XCTUnwrap(UdpVideoHeader.decode(from: packet))
            XCTAssertEqual(Int(header.fragIdx), i)
            XCTAssertEqual(header.fragCount, 2)
            XCTAssertEqual(header.frameSeq, 77)
            XCTAssertEqual(header.sessionId, 5)
            XCTAssertTrue(header.flags.contains(.keyframe), "KEYFRAME must be on every fragment")
            XCTAssertEqual(header.flags.contains(.endOfFrame), i == packets.count - 1)
        }
    }

    func testReassemblyOfFragmentsRestoresFrame() {
        let frame = Data((0..<5_000).map { UInt8($0 & 0xFF) })
        let packets = PacketFragmenter.fragment(frameData: frame, sessionId: 1, frameSeq: 1, ptsUs: 0, isKeyframe: false)
        let joined = packets.reduce(into: Data()) { $0.append($1.dropFirst(ProtocolConstants.udpHeaderSize)) }
        XCTAssertEqual(joined, frame)
    }

    func testEmptyOrOversizedFramesProduceNothing() {
        XCTAssertTrue(fragments(0).isEmpty)
        XCTAssertTrue(fragments(ProtocolConstants.maxFrameBytes + 1).isEmpty)
        XCTAssertEqual(fragments(ProtocolConstants.maxFrameBytes).count, ProtocolConstants.maxFragments)
    }
}

final class PairingCryptoTests: XCTestCase {
    func testPinIsSixDigits() {
        for _ in 0..<200 {
            let pin = PairingCrypto.generatePin6()
            XCTAssertEqual(pin.count, 6)
            XCTAssertTrue(PairingCrypto.isValidPin(pin))
        }
        XCTAssertFalse(PairingCrypto.isValidPin("12345"))
        XCTAssertFalse(PairingCrypto.isValidPin("12345a"))
        XCTAssertFalse(PairingCrypto.isValidPin("١٢٣٤٥٦"))  // non-ASCII digits are rejected
    }

    func testNonceAndSessionIdAreRandom() {
        XCTAssertEqual(PairingCrypto.generateNonce32().count, 32)
        XCTAssertNotEqual(PairingCrypto.generateNonce32(), PairingCrypto.generateNonce32())
        XCTAssertNotEqual(PairingCrypto.generateSessionId(), 0)
    }

    func testProofMatchesSharedVector() {
        XCTAssertEqual(PairingCrypto.computeProof(pin: "123456", nonce: Vectors.nonce0to31).hex, Vectors.proofPin123456Hex)
    }

    func testVerifyProof() {
        let nonce = PairingCrypto.generateNonce32()
        let proof = PairingCrypto.computeProof(pin: "482913", nonce: nonce)
        XCTAssertTrue(PairingCrypto.verifyProof(pin: "482913", nonce: nonce, proof: proof))
        XCTAssertFalse(PairingCrypto.verifyProof(pin: "482914", nonce: nonce, proof: proof))
        XCTAssertFalse(PairingCrypto.verifyProof(pin: "482913", nonce: PairingCrypto.generateNonce32(), proof: proof))
        XCTAssertFalse(PairingCrypto.verifyProof(pin: "482913", nonce: nonce, proof: proof.prefix(31)))
    }
}

final class AuthRateLimiterTests: XCTestCase {
    func testBlocksAfterFiveFailuresForThirtySeconds() {
        let limiter = AuthRateLimiter()
        let ip = "192.168.1.50"
        for i in 0..<4 {
            limiter.recordFailure(ip: ip, nowMs: UInt64(i) * 1_000)
            XCTAssertFalse(limiter.isBlocked(ip: ip, nowMs: UInt64(i) * 1_000))
        }
        limiter.recordFailure(ip: ip, nowMs: 5_000)
        XCTAssertTrue(limiter.isBlocked(ip: ip, nowMs: 5_000))
        XCTAssertTrue(limiter.isBlocked(ip: ip, nowMs: 34_999))
        XCTAssertFalse(limiter.isBlocked(ip: ip, nowMs: 35_000))
        XCTAssertFalse(limiter.isBlocked(ip: "192.168.1.51", nowMs: 5_000), "other IPs are unaffected")
    }

    func testFailuresOutsideWindowDoNotCount() {
        let limiter = AuthRateLimiter()
        for i in 0..<4 { limiter.recordFailure(ip: "a", nowMs: UInt64(i)) }
        limiter.recordFailure(ip: "a", nowMs: 61_000)  // the first four are older than 60 s
        XCTAssertFalse(limiter.isBlocked(ip: "a", nowMs: 61_000))
    }

    func testSuccessResetsCounter() {
        let limiter = AuthRateLimiter()
        for i in 0..<4 { limiter.recordFailure(ip: "a", nowMs: UInt64(i)) }
        limiter.recordSuccess(ip: "a")
        limiter.recordFailure(ip: "a", nowMs: 10)
        XCTAssertFalse(limiter.isBlocked(ip: "a", nowMs: 10))
    }
}

final class IdrThrottleTests: XCTestCase {
    func testMinimumIntervalIs150ms() {
        let throttle = IdrThrottle()
        let t0: UInt64 = 1_000_000_000
        XCTAssertTrue(throttle.shouldAllow(nowNs: t0))
        XCTAssertFalse(throttle.shouldAllow(nowNs: t0 + 50_000_000))
        XCTAssertFalse(throttle.shouldAllow(nowNs: t0 + 149_999_999))
        XCTAssertTrue(throttle.shouldAllow(nowNs: t0 + 150_000_000))
        XCTAssertFalse(throttle.shouldAllow(nowNs: t0 + 200_000_000))
    }
}
