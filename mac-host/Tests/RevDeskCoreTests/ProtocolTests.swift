import XCTest
@testable import RevDeskCore

/// Shared byte-exact vectors. The Java client test (android-app) asserts the very same bytes,
/// which is what keeps the Swift host and the Android client wire-compatible.
enum Vectors {
    static let pingFrameHex = "544d0109000000080102030405060708"
    /// v1 as first released: no trailing capabilities / input-state byte.
    static let helloPayloadV1Hex = "c350" + "0500" + "0320" + "3c" + "09c4" + "00"
    static let authOkPayloadV1Hex = "112233445566778805000320" + "3c00"
    static let helloPayloadHex = helloPayloadV1Hex + "01"  // capabilities: touch input
    static let helloPayloadAudioHex = helloPayloadV1Hex + "03"  // touch input + audio
    static let authOkPayloadHex = authOkPayloadV1Hex + "02"  // input state: active
    static let authOkPayloadAudioHex = authOkPayloadV1Hex + "02" + "01"  // input active, audio off
    static let setAudioOnHex = "01"
    static let audioStatusActiveHex = "02"
    static let helloPayloadLockHex = helloPayloadV1Hex + "0b"  // touch input + audio + input lock
    static let setInputLockOnHex = "01"
    static let inputLockStatusHex = "01" + "02"  // unlocked, by Ctrl+C on the Mac
    static let helloPayloadSwipeHex = helloPayloadV1Hex + "1b"  // touch input + audio + input lock + swipe tracking
    // ended, horizontal, travel -32768 (half the width, leftwards), 65536 per second, at (0x8000, 0x4000)
    static let inputSwipeTrackHex = "03" + "01" + "ffff8000" + "00010000" + "8000" + "4000"
    static let inputFeaturesHex = "01"  // swipe tracking
    static let inputPointerHex = "01" + "00" + "8000" + "4000"  // down, left, (0x8000, 0x4000)
    static let inputScrollHex = "01" + "fed4" + "04b0" + "1234" + "abcd"  // began, dx -300, dy 1200
    static let inputStatusHex = "01"  // needs permission
    static let inputSwipeHex = "03" + "01" + "8000" + "4000"  // 3 fingers, up, (0x8000, 0x4000)
    static let inputMoveRelHex = "fed4" + "04b0"  // dx -300, dy 1200
    static let inputTextHex = "01" + "0004" + "68616c6f"  // submitEnter=true, "halo"
    static let inputKeyHex = "01"  // Return
    static let udpHeaderHex = "54560103" + "1122334455667788" + "0a0b0c0d" + "0001" + "0002" + "0000000000bc614e"
    static let proofPin123456Hex = "5cbfc77e7c76a83d7bdc79d33dd1781f24fed8a1dbb7414ff0667a5d09aee2cf"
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
        let hello = HelloPayload(
            udpPort: 50_000, width: 1280, height: 800, fps: 60, bitrateKbps: 2_500, transport: .udp,
            capabilities: .touchInput)
        XCTAssertEqual(hello.encode().hex, Vectors.helloPayloadHex)
        XCTAssertEqual(try HelloPayload.decode(hello.encode()), hello)
        XCTAssertThrowsError(try HelloPayload.decode(Data([0xC3, 0x50])))
    }

    func testHelloFromOlderTabletHasNoCapabilities() throws {
        let hello = try HelloPayload.decode(Data(hex: Vectors.helloPayloadV1Hex))
        XCTAssertEqual(hello.capabilities, [])
        XCTAssertEqual(hello.bitrateKbps, 2_500)
    }

    func testAuthOkMatchesSharedVector() throws {
        let legacy = try AuthOkPayload.decode(Data(hex: Vectors.authOkPayloadHex))
        XCTAssertEqual(legacy.inputState, .active)
        XCTAssertEqual(legacy.audioState, .unavailable)
        let ok = AuthOkPayload(
            sessionId: 0x1122_3344_5566_7788, width: 1280, height: 800, fps: 60, transport: .udp,
            inputState: .active, audioState: .unavailable)
        XCTAssertEqual(ok.encode().hex, Vectors.authOkPayloadHex + "00")
        XCTAssertEqual(try AuthOkPayload.decode(ok.encode()), ok)
    }

    func testAuthOkFromOlderHostMeansNoTouchInput() throws {
        XCTAssertEqual(try AuthOkPayload.decode(Data(hex: Vectors.authOkPayloadV1Hex)).inputState, .unavailable)
        XCTAssertEqual(try AuthOkPayload.decode(Data(hex: Vectors.authOkPayloadV1Hex + "09")).inputState, .unavailable)
        XCTAssertEqual(try AuthOkPayload.decode(Data(hex: Vectors.authOkPayloadV1Hex)).audioState, .unavailable)
        XCTAssertEqual(try AuthOkPayload.decode(Data(hex: Vectors.authOkPayloadHex)).audioState, .unavailable)
        XCTAssertEqual(try AuthOkPayload.decode(Data(hex: Vectors.authOkPayloadV1Hex + "0209")).audioState, .unavailable)
    }

    func testAudioCapabilitiesAndControlPayloads() throws {
        let hello = HelloPayload(
            udpPort: 50_000, width: 1280, height: 800, fps: 60, bitrateKbps: 2_500, transport: .udp,
            capabilities: [.touchInput, .audio])
        XCTAssertEqual(hello.encode().hex, Vectors.helloPayloadAudioHex)
        XCTAssertEqual(try HelloPayload.decode(hello.encode()).capabilities, [.touchInput, .audio])

        let ok = AuthOkPayload(
            sessionId: 0x1122_3344_5566_7788, width: 1280, height: 800, fps: 60, transport: .udp,
            inputState: .active, audioState: .off)
        XCTAssertEqual(ok.encode().hex, Vectors.authOkPayloadAudioHex)
        XCTAssertEqual(try AuthOkPayload.decode(ok.encode()), ok)

        XCTAssertEqual(SetAudioPayload(enabled: true).encode().hex, Vectors.setAudioOnHex)
        XCTAssertTrue(try SetAudioPayload.decode(Data(hex: "01")).enabled)
        XCTAssertFalse(try SetAudioPayload.decode(Data(hex: "00")).enabled)
        XCTAssertThrowsError(try SetAudioPayload.decode(Data(hex: "02")))
        XCTAssertThrowsError(try SetAudioPayload.decode(Data()))

        XCTAssertEqual(AudioStatusPayload(state: .active).encode().hex, Vectors.audioStatusActiveHex)
        XCTAssertEqual(try AudioStatusPayload.decode(Data(hex: "01")).state, .off)
        XCTAssertEqual(try AudioStatusPayload.decode(Data(hex: "09")).state, .unavailable)

        for type in [ControlMessageType.setAudio, .tcpAudioFrame, .audioStatus] {
            let frame = ControlFrame(type: type, payload: Data([1]))
            XCTAssertEqual(try XCTUnwrap(ControlFrame.decode(from: frame.encode())).frame, frame)
        }
        XCTAssertEqual(ControlMessageType.setAudio.rawValue, 0x15)
        XCTAssertEqual(ControlMessageType.tcpAudioFrame.rawValue, 0x16)
        XCTAssertEqual(ControlMessageType.audioStatus.rawValue, 0x17)
    }

    func testInputPayloadsMatchSharedVectors() throws {
        let pointer = InputPointerPayload(action: .down, button: .left, x: 0x8000, y: 0x4000)
        XCTAssertEqual(pointer.encode().hex, Vectors.inputPointerHex)
        XCTAssertEqual(try InputPointerPayload.decode(pointer.encode()), pointer)

        let scroll = InputScrollPayload(phase: .began, dx: -300, dy: 1_200, x: 0x1234, y: 0xABCD)
        XCTAssertEqual(scroll.encode().hex, Vectors.inputScrollHex)
        XCTAssertEqual(try InputScrollPayload.decode(scroll.encode()), scroll)

        XCTAssertEqual(InputStatusPayload(state: .needsPermission).encode().hex, Vectors.inputStatusHex)
        XCTAssertEqual(try InputStatusPayload.decode(Data(hex: "03")).state, .dryRun)
    }

    func testInputPayloadsRejectBadValues() {
        XCTAssertThrowsError(try InputPointerPayload.decode(Data(hex: "0900" + "0000" + "0000")))  // action 9
        XCTAssertThrowsError(try InputPointerPayload.decode(Data(hex: "0102" + "0000" + "0000")))  // button 2
        XCTAssertThrowsError(try InputPointerPayload.decode(Data(hex: "0100" + "0000")))  // truncated
        XCTAssertThrowsError(try InputScrollPayload.decode(Data(hex: "09" + "0000" + "0000" + "0000" + "0000")))  // phase 9
        XCTAssertThrowsError(try InputScrollPayload.decode(Data(hex: "02" + "0000")))  // truncated
    }

    func testInputLockPayloads() throws {
        XCTAssertEqual(SetInputLockPayload(locked: true).encode().hex, Vectors.setInputLockOnHex)
        XCTAssertFalse(try SetInputLockPayload.decode(Data(hex: "00")).locked)
        XCTAssertThrowsError(try SetInputLockPayload.decode(Data(hex: "02")))
        XCTAssertThrowsError(try SetInputLockPayload.decode(Data()))

        let status = InputLockStatusPayload(state: .unlocked, reason: .macShortcut)
        XCTAssertEqual(status.encode().hex, Vectors.inputLockStatusHex)
        XCTAssertEqual(try InputLockStatusPayload.decode(status.encode()), status)
        // No reason byte, unknown future values: read as none / unavailable, never fail the session.
        XCTAssertEqual(try InputLockStatusPayload.decode(Data(hex: "02")), InputLockStatusPayload(state: .locked))
        XCTAssertEqual(try InputLockStatusPayload.decode(Data(hex: "09ff")), InputLockStatusPayload(state: .unavailable))
        XCTAssertThrowsError(try InputLockStatusPayload.decode(Data()))
        XCTAssertTrue(InputLockState.lockedKeyboardOpen.isLocked)
        XCTAssertFalse(InputLockState.unlocked.isLocked)
    }

    func testInputLockMessagesAndCapability() throws {
        for type in [ControlMessageType.setInputLock, .inputLockStatus] {
            let frame = ControlFrame(type: type, payload: Data([1, 2]))
            XCTAssertEqual(try XCTUnwrap(ControlFrame.decode(from: frame.encode())).frame, frame)
        }
        XCTAssertEqual(ControlMessageType.setInputLock.rawValue, 0x18)
        XCTAssertEqual(ControlMessageType.inputLockStatus.rawValue, 0x19)
        let hello = try HelloPayload.decode(Data(hex: Vectors.helloPayloadLockHex))
        XCTAssertTrue(hello.capabilities.contains(.inputLock))
        XCTAssertTrue(hello.capabilities.contains(.touchInput))
        XCTAssertTrue(hello.capabilities.contains(.audio))
    }

    func testSwipeTrackPayloads() throws {
        let track = InputSwipeTrackPayload(phase: .ended, axis: .horizontal, travel: -32_768, velocity: 65_536, x: 0x8000, y: 0x4000)
        XCTAssertEqual(track.encode().hex, Vectors.inputSwipeTrackHex)
        XCTAssertEqual(try InputSwipeTrackPayload.decode(Data(hex: Vectors.inputSwipeTrackHex)), track)
        XCTAssertThrowsError(try InputSwipeTrackPayload.decode(Data(hex: "05" + "01" + "00000000" + "00000000" + "0000" + "0000")))
        XCTAssertThrowsError(try InputSwipeTrackPayload.decode(Data(hex: "01" + "03" + "00000000" + "00000000" + "0000" + "0000")))
        XCTAssertThrowsError(try InputSwipeTrackPayload.decode(Data(hex: "01" + "01" + "0000")))  // truncated

        let features = InputFeaturesPayload(features: .swipeTracking)
        XCTAssertEqual(features.encode().hex, Vectors.inputFeaturesHex)
        // Bits a later host adds are kept as unknown, never an error.
        XCTAssertTrue(try InputFeaturesPayload.decode(Data(hex: "ff")).features.contains(.swipeTracking))
        XCTAssertThrowsError(try InputFeaturesPayload.decode(Data()))

        XCTAssertEqual(ControlMessageType.inputSwipeTrack.rawValue, 0x1A)
        XCTAssertEqual(ControlMessageType.inputFeatures.rawValue, 0x1B)
        let hello = try HelloPayload.decode(Data(hex: Vectors.helloPayloadSwipeHex))
        XCTAssertTrue(hello.capabilities.contains(.swipeTracking))
        XCTAssertTrue(hello.capabilities.contains(.inputLock))
    }

    func testInputMessagesAreKnownControlFrames() throws {
        for type in [ControlMessageType.inputPointer, .inputScroll, .inputStatus, .inputSwipe, .inputMoveRel, .inputText, .inputKey] {
            let frame = ControlFrame(type: type, payload: Data([1, 2]))
            XCTAssertEqual(try XCTUnwrap(ControlFrame.decode(from: frame.encode())).frame, frame)
        }
        XCTAssertEqual(ControlMessageType.inputPointer.rawValue, 0x0D)
        XCTAssertEqual(ControlMessageType.inputStatus.rawValue, 0x0F)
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
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 60, bitrateKbps: 499).validated())
        XCTAssertNoThrow(try UpdateParamsPayload(fps: 60, bitrateKbps: 12_000).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 60, bitrateKbps: 12_001).validated())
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

final class InputMappingTests: XCTestCase {
    func testCornersMapInsideTheDisplay() {
        let bounds = CGRect(x: 1512, y: 0, width: 1280, height: 800)  // right of a 1512-wide main display
        XCTAssertEqual(InputMapping.point(x: 0, y: 0, in: bounds), CGPoint(x: 1512, y: 0))
        XCTAssertEqual(InputMapping.point(x: 65_535, y: 65_535, in: bounds), CGPoint(x: 1512 + 1279, y: 799))
        let middle = InputMapping.point(x: 32_768, y: 32_768, in: bounds)
        XCTAssertEqual(middle.x, 1512 + 640, accuracy: 0.1)
        XCTAssertEqual(middle.y, 400, accuracy: 0.1)
    }

    func testHiDpiDisplayUsesPoints() {
        let bounds = CGRect(x: -640, y: -400, width: 640, height: 400)  // 1280x800 pixels at 2x, left-above main
        let p = InputMapping.point(x: 32_768, y: 0, in: bounds)
        XCTAssertEqual(p.x, -320, accuracy: 0.1)
        XCTAssertEqual(p.y, -400)
    }

    func testScrollDistanceFollowsTheFingers() {
        let d = InputMapping.distance(dx: -6_554, dy: 13_107, in: CGSize(width: 1280, height: 800))
        XCTAssertEqual(d.dx, -128, accuracy: 0.1)  // a tenth of the width, to the left
        XCTAssertEqual(d.dy, 160, accuracy: 0.1)  // a fifth of the height, down
    }

    func testSwipePayloadAndShortcuts() throws {
        let swipe = InputSwipePayload(fingers: 3, direction: .up, x: 0x8000, y: 0x4000)
        XCTAssertEqual(swipe.encode().hex, Vectors.inputSwipeHex)
        XCTAssertEqual(try InputSwipePayload.decode(swipe.encode()), swipe)
        XCTAssertThrowsError(try InputSwipePayload.decode(Data([0, 1, 0, 0, 0, 0])))  // zero fingers
        XCTAssertThrowsError(try InputSwipePayload.decode(Data([3, 9, 0, 0, 0, 0])))  // unknown direction
        XCTAssertThrowsError(try InputSwipePayload.decode(Data([3, 1, 0])))  // truncated

        XCTAssertEqual(InputMapping.swipeShortcut(for: .up).keyCode, 126)
        XCTAssertEqual(InputMapping.swipeShortcut(for: .down).keyCode, 125)
        XCTAssertEqual(InputMapping.swipeShortcut(for: .left).keyCode, 124)
        XCTAssertEqual(InputMapping.swipeShortcut(for: .right).keyCode, 123)
    }

    func testMoveRelAndPointerHerePayloads() throws {
        let moveRel = InputMoveRelPayload(dx: -300, dy: 1_200)
        XCTAssertEqual(moveRel.encode().hex, Vectors.inputMoveRelHex)
        XCTAssertEqual(try InputMoveRelPayload.decode(moveRel.encode()), moveRel)
        XCTAssertEqual(ControlFrame(type: .inputMoveRel, payload: moveRel.encode()).encode().hex, "544d011100000004" + Vectors.inputMoveRelHex)
        XCTAssertThrowsError(try InputMoveRelPayload.decode(Data([0, 1])))

        let downHere = InputPointerPayload(action: .downHere, button: .left, x: 0, y: 0)
        XCTAssertEqual(try InputPointerPayload.decode(downHere.encode()).action, .downHere)
        let upHere = InputPointerPayload(action: .upHere, button: .right, x: 0, y: 0)
        XCTAssertEqual(try InputPointerPayload.decode(upHere.encode()).action, .upHere)
        let downDragHere = InputPointerPayload(action: .downDragHere, button: .left, x: 0, y: 0)
        XCTAssertEqual(try InputPointerPayload.decode(downDragHere.encode()).action, .downDragHere)
        let scrollHere = InputScrollPayload(phase: .beganAtCursor, dx: 0, dy: 0, x: 0, y: 0)
        XCTAssertEqual(try InputScrollPayload.decode(scrollHere.encode()).phase, .beganAtCursor)
    }

    func testRelativePointMovesAcrossDisplaysAndClamps() {
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let tablet = CGRect(x: 1512, y: 182, width: 1280, height: 800)
        // Starts at top-left of tablet, moves right & down with 1.25x scale.
        let p = InputMapping.relativePoint(
            from: CGPoint(x: 1520, y: 190), dx: 6_554, dy: 3_277, in: tablet.size, displayBounds: [main, tablet])
        XCTAssertEqual(p.x, 1520 + 128 * 1.25, accuracy: 0.5)
        XCTAssertEqual(p.y, 190 + 40 * 1.25, accuracy: 0.5)
        // Moving far left from tablet crosses seamlessly onto main display.
        let onMain = InputMapping.relativePoint(
            from: CGPoint(x: 1520, y: 500), dx: -10_000, dy: 0, in: tablet.size, displayBounds: [main, tablet])
        XCTAssertTrue(main.contains(onMain))
        // Moving far past right edge clamps inside tablet bounds.
        let clamped = InputMapping.relativePoint(
            from: CGPoint(x: 2700, y: 500), dx: 30_000, dy: 0, in: tablet.size, displayBounds: [main, tablet])
        XCTAssertEqual(clamped.x, 2791, accuracy: 0.01)
    }

    func testTextAndKeyPayloadsAndChunking() throws {
        let text = InputTextPayload(text: "halo", submitEnter: true)
        XCTAssertEqual(text.encode().hex, Vectors.inputTextHex)
        XCTAssertEqual(try InputTextPayload.decode(text.encode()), text)
        XCTAssertEqual(ControlFrame(type: .inputText, payload: text.encode()).encode().hex, "544d011200000007" + Vectors.inputTextHex)
        XCTAssertThrowsError(try InputTextPayload.decode(Data([0, 0x10, 0x01])))  // oversized length header
        XCTAssertThrowsError(try InputTextPayload.decode(Data([0, 0x00, 0x02, 0xFF, 0xFF])))  // invalid utf8

        let key = InputKeyPayload(key: .returnKey)
        XCTAssertEqual(key.encode().hex, Vectors.inputKeyHex)
        XCTAssertEqual(try InputKeyPayload.decode(key.encode()), key)
        XCTAssertThrowsError(try InputKeyPayload.decode(Data([9])))

        // Long string with emoji and CRLF newline splits without breaking surrogate pairs.
        let segments = InputMapping.splitTextSegments("123456789012345😀\r\nok")
        XCTAssertEqual(segments, [.text("123456789012345"), .text("😀"), .returnKey, .text("ok")])

        XCTAssertEqual(ControlFrame(type: .showKeyboard).encode().hex, "544d011400000000")
    }

    func testEditableAccessibilityElementClassification() {
        XCTAssertTrue(InputMapping.isEditableAccessibilityElement(role: "AXTextField", subrole: nil))
        XCTAssertTrue(InputMapping.isEditableAccessibilityElement(role: "AXTextArea", subrole: nil))
        XCTAssertTrue(InputMapping.isEditableAccessibilityElement(role: "AXSearchField", subrole: nil))
        XCTAssertTrue(InputMapping.isEditableAccessibilityElement(role: "AXComboBox", subrole: nil))
        XCTAssertTrue(InputMapping.isEditableAccessibilityElement(role: "AXGroup", subrole: "AXSecureTextField"))
        XCTAssertTrue(InputMapping.isEditableAccessibilityElement(role: "AXGroup", subrole: nil, hasEditableAncestor: true))
        XCTAssertFalse(InputMapping.isEditableAccessibilityElement(role: "AXTextField", subrole: nil, enabled: false))
        XCTAssertFalse(InputMapping.isEditableAccessibilityElement(role: "AXButton", subrole: nil))
        XCTAssertFalse(InputMapping.isEditableAccessibilityElement(role: nil, subrole: nil))
    }
}

final class ClickCounterTests: XCTestCase {
    func testDoubleAndTripleClick() {
        var clicks = ClickCounter()
        XCTAssertEqual(clicks.press(.left, at: CGPoint(x: 100, y: 100), now: 10.0, interval: 0.5), 1)
        XCTAssertEqual(clicks.press(.left, at: CGPoint(x: 110, y: 104), now: 10.3, interval: 0.5), 2)
        XCTAssertEqual(clicks.press(.left, at: CGPoint(x: 104, y: 98), now: 10.6, interval: 0.5), 3)
        XCTAssertEqual(clicks.press(.left, at: CGPoint(x: 104, y: 98), now: 10.9, interval: 0.5), 3)  // capped
    }

    func testSlowFarOrOtherButtonStartsOver() {
        var clicks = ClickCounter()
        _ = clicks.press(.left, at: CGPoint(x: 100, y: 100), now: 1.0, interval: 0.5)
        XCTAssertEqual(clicks.press(.left, at: CGPoint(x: 100, y: 100), now: 1.6, interval: 0.5), 1)  // too slow
        XCTAssertEqual(clicks.press(.left, at: CGPoint(x: 140, y: 100), now: 1.8, interval: 0.5), 1)  // too far
        XCTAssertEqual(clicks.press(.right, at: CGPoint(x: 140, y: 100), now: 1.9, interval: 0.5), 1)  // other button
        clicks.reset()
        XCTAssertEqual(clicks.press(.right, at: CGPoint(x: 140, y: 100), now: 2.0, interval: 0.5), 1)
    }
}

final class HardwareKeyProtocolTests: XCTestCase {
    func testInputHardwareKeyRoundTrip() throws {
        let key = InputHardwareKeyPayload(down: true, isRepeat: true, keyCode: 8, modifiers: [.command, .shift])
        XCTAssertEqual(key.encode().hex, "03000809")
        XCTAssertEqual(try InputHardwareKeyPayload.decode(key.encode()), key)
        let up = try InputHardwareKeyPayload.decode(Data(hex: "00007b00"))
        XCTAssertFalse(up.down)
        XCTAssertEqual(up.keyCode, 123)
        XCTAssertEqual(up.modifiers, [])
        XCTAssertThrowsError(try InputHardwareKeyPayload.decode(Data(hex: "01008000")))  // past kVK range
        XCTAssertThrowsError(try InputHardwareKeyPayload.decode(Data(hex: "010008")))    // truncated
        XCTAssertEqual(ControlMessageType.inputHardwareKey.rawValue, 0x1C)
        XCTAssertEqual(ClientCapabilities.hardwareKeyboard.rawValue, 0x20)
        XCTAssertEqual(HostInputFeatures.hardwareKeyboard.rawValue, 0x02)
    }

    func testHardwareKeyClassification() {
        XCTAssertTrue(InputHardwareKeyPayload(down: true, keyCode: 56).isModifierKey)   // Shift
        XCTAssertFalse(InputHardwareKeyPayload(down: true, keyCode: 0).isModifierKey)   // A
        XCTAssertTrue(InputHardwareKeyPayload(down: true, keyCode: 0).isCharacterKey)
        XCTAssertFalse(InputHardwareKeyPayload(down: true, keyCode: 123).isCharacterKey) // ←
        XCTAssertFalse(InputHardwareKeyPayload(down: true, keyCode: 55).isCharacterKey)  // ⌘
        XCTAssertFalse(InputHardwareKeyPayload(down: true, keyCode: 36).isCharacterKey)  // Return
    }

    func testInputMouseRelRoundTrip() throws {
        let m = InputMouseRelPayload(dx: -3, dy: 300, buttons: [.left, .middle], wheelV: -1, wheelH: 2)
        XCTAssertEqual(m.encode().hex, "fffd012c05ff02")
        XCTAssertEqual(try InputMouseRelPayload.decode(m.encode()), m)
        XCTAssertThrowsError(try InputMouseRelPayload.decode(Data(hex: "fffd012c05ff")))
        XCTAssertEqual(ControlMessageType.inputMouseRel.rawValue, 0x1D)
        XCTAssertEqual(ClientCapabilities.mouseRelative.rawValue, 0x40)
        XCTAssertEqual(HostInputFeatures.mouseRelative.rawValue, 0x04)
    }

    func testMouseAcceleration() {
        XCTAssertEqual(MouseAcceleration.points(dx: 0, dy: 0).dx, 0)
        let flat = MouseAcceleration.points(dx: 5, dy: 0, scaling: 0)
        XCTAssertEqual(flat.dx, 5 * MouseAcceleration.baseGain, accuracy: 1e-9)
        let top = MouseAcceleration.points(dx: 40, dy: 0).dx / 40
        XCTAssertLessThan(top, 2, "never more than 2 pt per count at the default speed")
        let slow = MouseAcceleration.points(dx: 1, dy: 0).dx
        let fast = MouseAcceleration.points(dx: 30, dy: 0).dx / 30
        XCTAssertGreaterThan(fast, slow, "fast hands get more points per count")
        let capped = MouseAcceleration.points(dx: 1000, dy: 0).dx / 1000
        let atCap = MouseAcceleration.points(dx: 40, dy: 0).dx / 40
        XCTAssertEqual(capped, atCap, accuracy: 1e-9, "gain stops growing past the cap")
        let diag = MouseAcceleration.points(dx: 3, dy: -4)
        XCTAssertEqual(diag.dx / diag.dy, -0.75, accuracy: 1e-9, "direction kept")
    }

    func testWheelLines() {
        XCTAssertEqual(MouseAcceleration.wheelLines(wheelV: 1, wheelH: 0, natural: false).v, 3, "away = up, classic")
        XCTAssertEqual(MouseAcceleration.wheelLines(wheelV: 1, wheelH: 0, natural: true).v, -3, "natural flips")
        XCTAssertEqual(MouseAcceleration.wheelLines(wheelV: 0, wheelH: 1, natural: false).h, -3, "tilt right")
    }

    func testClampAcrossDisplays() {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let revdesk = CGRect(x: 1512, y: 0, width: 1280, height: 800)
        let onRevdesk = InputMapping.clamp(CGPoint(x: 1600, y: 100), to: [laptop, revdesk])
        XCTAssertEqual(onRevdesk, CGPoint(x: 1600, y: 100))
        let below = InputMapping.clamp(CGPoint(x: 2000, y: 900), to: [laptop, revdesk])
        XCTAssertEqual(below, CGPoint(x: 2000, y: 799))
    }
}
