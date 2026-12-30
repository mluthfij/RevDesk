import Foundation
import RevDeskCore
import XCTest

/// Byte-exact wire samples shared with the other implementations of protocol v1 (the Windows host
/// in `windows-host/` reads the same file). Every value is built from fixed inputs, so this test
/// fails as soon as RevDeskCore's encoding drifts from `testdata/protocol/golden-vectors.json`.
///
/// Regenerate after an intended wire change:
///   TABMON_WRITE_GOLDEN=1 swift test --filter GoldenVectorsTests
final class GoldenVectorsTests: XCTestCase {
    static let fileURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // RevDeskCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // mac-host
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("testdata/protocol/golden-vectors.json")

    func testGoldenVectorsMatchRevDeskCore() throws {
        let vectors = Self.makeVectors()
        let json = try Self.encode(vectors)
        if ProcessInfo.processInfo.environment["TABMON_WRITE_GOLDEN"] == "1" {
            try FileManager.default.createDirectory(
                at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try json.write(to: Self.fileURL)
            return
        }
        let onDisk = try Data(contentsOf: Self.fileURL)
        let stored = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: onDisk) as? [String: Any])?["vectors"] as? [String: String])
        XCTAssertEqual(Set(stored.keys), Set(vectors.keys), "regenerate with TABMON_WRITE_GOLDEN=1")
        for (name, hex) in vectors.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(stored[name], hex, name)
        }
    }

    // MARK: - Fixed inputs (the other implementations use the same values)

    static let nonce = Data((0xA0...0xBF).map { UInt8($0) })  // 32 bytes
    static let deviceId = Data((0x00...0x0F).map { UInt8($0) })
    static let hostId = Data((0xF0...0xFF).map { UInt8($0) })
    static let pin = "123456"
    static let passphrase = "kata sandi panjang"

    static func makeVectors() -> [String: String] {
        var v: [String: Data] = [:]

        // Framing.
        v["control_frame_ping"] = ControlFrame(type: .ping, payload: PingPayload(timestampMs: 0x0102_0304_0506_0708).encode()).encode()
        v["control_frame_show_keyboard"] = ControlFrame(type: .showKeyboard).encode()
        v["control_frame_auth_fail_bad_pin"] = ControlFrame(type: .authFail, payload: Data([AuthFailReason.badPin.rawValue])).encode()

        // Handshake.
        let caps: ClientCapabilities = [.touchInput, .audio, .pairing, .inputLock, .swipeTracking, .hardwareKeyboard, .mouseRelative, .microphone]
        let hello = HelloPayload(udpPort: 50_123, width: 1_280, height: 800, fps: 60, bitrateKbps: 2_500, transport: .udp, capabilities: caps)
        v["hello_base"] = hello.encode()
        var fullHello = hello.encode()
        fullHello.append(HelloIdentity(deviceId: deviceId, name: "Tab Uji ✓").encode())
        fullHello.append(ClientCapabilitiesExt([.camera, .remoteAccess, .clipboard]).rawValue)
        v["hello_full"] = fullHello
        v["hello_v1_tcp_no_caps"] = HelloPayload(udpPort: 0, width: 1_280, height: 800, fps: 30, bitrateKbps: 1_000, transport: .tcp).encode().prefix(10)
        v["challenge_pairing"] = PairingChallenge(nonce: nonce, knownDevice: true, hostId: hostId).encode()
        v["proof_pin"] = PairingCrypto.computeProof(pin: pin, nonce: nonce)
        v["proof_passphrase"] = PairingCrypto.computeProof(pin: passphrase, nonce: nonce)
        let deviceKey = DevicePairing.deriveDeviceKey(secret: pin, nonce: nonce, deviceId: deviceId, hostId: hostId)
        v["device_key"] = deviceKey
        v["device_proof"] = DevicePairing.computeProof(deviceKey: deviceKey, nonce: nonce)
        var authOk = AuthOkPayload(
            sessionId: 0x1122_3344_5566_7788, width: 1_280, height: 800, fps: 60, transport: .udp,
            inputState: .active, audioState: .off).encode()
        authOk.append(AuthOkPairing(status: .newlyPaired, hostId: hostId, hostName: "TabMon @ PC-Uji").encode())
        v["auth_ok_pairing"] = authOk
        v["auth_ok_v1"] = AuthOkPayload(sessionId: 1, width: 1_280, height: 800, fps: 30, transport: .tcp).encode().prefix(14)
        v["input_features_all"] = InputFeaturesPayload(features: [.swipeTracking, .hardwareKeyboard, .mouseRelative, .videoAck]).encode()

        // Stream control.
        v["video_config"] = VideoConfigPayload(sps: Data([0x67, 0x42, 0xC0, 0x1F]), pps: Data([0x68, 0xCE, 0x3C, 0x80])).encode()
        v["request_idr"] = RequestIdrPayload(lastGoodSeq: 0xDEAD_BEEF).encode()
        v["update_params"] = UpdateParamsPayload(fps: 30, bitrateKbps: 1_500).encode()
        v["video_ack"] = VideoAckPayload(frameSeq: 0x0102_0304).encode()
        v["input_status_dry_run"] = InputStatusPayload(state: .dryRun).encode()
        v["audio_status_active"] = AudioStatusPayload(state: .active).encode()
        v["input_lock_status"] = InputLockStatusPayload(state: .lockedKeyboardOpen, reason: .macClicks).encode()

        // Touch and keyboard input.
        v["input_pointer"] = InputPointerPayload(action: .downDragHere, button: .right, x: 0x1234, y: 0xFEDC).encode()
        v["input_scroll"] = InputScrollPayload(phase: .momentum, dx: -1_234, dy: 32_000, x: 100, y: 65_535).encode()
        v["input_swipe"] = InputSwipePayload(fingers: 3, direction: .left, x: 30_000, y: 40_000).encode()
        v["input_swipe_track"] = InputSwipeTrackPayload(phase: .ended, axis: .horizontal, travel: -20_000, velocity: 123_456, x: 1, y: 2).encode()
        v["input_move_rel"] = InputMoveRelPayload(dx: -300, dy: 299).encode()
        v["input_text"] = InputTextPayload(text: "Halo ✓ 👋\n", submitEnter: true).encode()
        v["input_key"] = InputKeyPayload(key: .escape).encode()
        v["input_hardware_key"] = InputHardwareKeyPayload(down: true, isRepeat: true, keyCode: 126, modifiers: [.shift, .command]).encode()
        v["input_mouse_rel"] = InputMouseRelPayload(dx: -5, dy: 7, buttons: [.left, .back], wheelV: -2, wheelH: 1).encode()
        v["set_audio_on"] = SetAudioPayload(enabled: true).encode()
        v["set_input_lock_on"] = SetInputLockPayload(locked: true).encode()

        // Video transport.
        let frame = Data([0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00, 0x33])
        var tcpVideo = TcpVideoFrameHeader(frameSeq: 7, flags: [.keyframe, .endOfFrame], ptsUs: 123_456_789).encode()
        tcpVideo.append(frame)
        v["tcp_video_frame"] = ControlFrame(type: .tcpVideoFrame, payload: tcpVideo).encode()
        let big = Data((0..<2_500).map { UInt8(($0 * 7) & 0xFF) })
        let datagrams = PacketFragmenter.fragment(
            frameData: big, sessionId: 0x0102_0304_0506_0708, frameSeq: 42, ptsUs: 99, isKeyframe: true)
        for (index, datagram) in datagrams.enumerated() { v["udp_fragment_\(index)"] = datagram }

        // SPS rewrite (inputs: a VideoToolbox SPS that is already low latency, x264 baseline and high).
        let spsInputs = [
            "videotoolbox": "2742c028898a4028032d3506010607840215",
            "x264_baseline": "6742c028d90050065b0110000003001000000788f1832480",
            "x264_high": "67640028acb200a00cb60220000003002000000f11e30649",
        ]
        var spsSamples = spsInputs.mapValues { Self.data(hex: $0) }
        // Constructed: Baseline 1280x800 without any VUI (the rewrite adds one).
        var noVui = BitWriter()
        noVui.u(8, 66); noVui.u(8, 0xC0); noVui.u(8, 40); noVui.ue(0)
        noVui.ue(0); noVui.ue(2); noVui.ue(1); noVui.u(1, 0)
        noVui.ue(79); noVui.ue(49); noVui.u(1, 1); noVui.u(1, 1); noVui.u(1, 0)
        noVui.u(1, 0)
        noVui.trailingBits()
        spsSamples["constructed_no_vui"] = Data([0x67]) + Data(H264Bitstream.addEmulationPrevention(noVui.bytes))
        // Constructed: Main 1280x720, 2 reference frames, VUI with colour and timing but no bitstream restriction.
        var timing = BitWriter()
        timing.u(8, 77); timing.u(8, 0x40); timing.u(8, 31); timing.ue(0)
        timing.ue(0); timing.ue(0); timing.ue(4); timing.ue(2); timing.u(1, 0)
        timing.ue(79); timing.ue(44); timing.u(1, 1); timing.u(1, 1); timing.u(1, 0)
        timing.u(1, 1)  // vui_parameters_present_flag
        timing.u(1, 0); timing.u(1, 0)  // aspect ratio, overscan
        timing.u(1, 1); timing.u(3, 5); timing.u(1, 0); timing.u(1, 1); timing.u(8, 1); timing.u(8, 1); timing.u(8, 1)
        timing.u(1, 0)  // chroma loc
        timing.u(1, 1); timing.u(32, 1); timing.u(32, 120); timing.u(1, 1)
        timing.u(1, 0); timing.u(1, 0); timing.u(1, 0)  // nal hrd, vcl hrd, pic_struct
        timing.u(1, 0)  // bitstream_restriction_flag
        timing.trailingBits()
        spsSamples["constructed_vui_timing"] = Data([0x67]) + Data(H264Bitstream.addEmulationPrevention(timing.bytes))
        for (name, sps) in spsSamples {
            v["sps_in_\(name)"] = sps
            v["sps_out_\(name)"] = H264SpsRewriter.withLowLatencyVui(sps) ?? Data()
        }

        // Pairing QR (UTF-8 of the URI).
        let qr = QrPayload(routes: [
            .init(mode: .lan, host: "192.168.1.42", port: 47_910),
            .init(mode: .usb, host: "127.0.0.1", port: 47_910),
            .init(mode: .wss, host: "wss://tabmon.example.workers.dev", port: 443),
        ], secret: passphrase)
        v["qr_uri_utf8"] = Data((qr?.encodeURI() ?? "").utf8)

        return v.mapValues { $0.map { String(format: "%02x", $0) }.joined() }
    }

    static func encode(_ vectors: [String: String]) throws -> Data {
        let object: [String: Any] = [
            "about": "TabMon protocol v1 golden vectors (hex). Generated by mac-host GoldenVectorsTests; see that file for the inputs.",
            "vectors": vectors,
        ]
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        return data
    }

    static func data(hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }
}
