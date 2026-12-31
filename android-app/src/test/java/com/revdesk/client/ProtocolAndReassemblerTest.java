package com.revdesk.client;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.net.SocketTimeoutException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * Zero-dependency test runner (plain {@code main}, run by test.sh).
 *
 * <p>The hex vectors are the very same ones asserted by mac-host's ProtocolTests.swift: if both
 * suites pass, the Swift host and this client agree on every byte of the wire protocol.
 */
public final class ProtocolAndReassemblerTest {
    // Shared with mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift (enum Vectors).
    static final String PING_FRAME_HEX = "544d0109000000080102030405060708";
    /** v1 as first released: no trailing capabilities / input-state byte. */
    static final String HELLO_PAYLOAD_V1_HEX = "c350" + "0500" + "0320" + "3c" + "09c4" + "00";
    static final String AUTH_OK_PAYLOAD_V1_HEX = "112233445566778805000320" + "3c00";
    static final String HELLO_PAYLOAD_HEX = HELLO_PAYLOAD_V1_HEX + "01"; // capabilities: touch input
    static final String HELLO_PAYLOAD_AUDIO_HEX = HELLO_PAYLOAD_V1_HEX + "03"; // touch + audio
    static final String AUTH_OK_PAYLOAD_HEX = AUTH_OK_PAYLOAD_V1_HEX + "02"; // input state: active
    static final String AUTH_OK_PAYLOAD_AUDIO_HEX = AUTH_OK_PAYLOAD_V1_HEX + "02" + "01"; // input active, audio off
    static final String INPUT_POINTER_HEX = "01" + "00" + "8000" + "4000"; // down, left, (0x8000, 0x4000)
    static final String INPUT_SCROLL_HEX = "01" + "fed4" + "04b0" + "1234" + "abcd"; // began, dx -300, dy 1200
    static final String INPUT_STATUS_HEX = "01"; // needs permission
    static final String INPUT_SWIPE_HEX = "03" + "01" + "8000" + "4000"; // 3 fingers, up, (0x8000, 0x4000)
    static final String INPUT_MOVE_REL_HEX = "fed4" + "04b0"; // dx -300, dy 1200
    static final String INPUT_TEXT_HEX = "01" + "0004" + "68616c6f"; // submitEnter=true, "halo"
    static final String INPUT_KEY_HEX = "01"; // Return
    static final String UDP_HEADER_HEX = "54560103" + "1122334455667788" + "0a0b0c0d" + "0001" + "0002" + "0000000000bc614e";
    static final String VIDEO_CONFIG_HEX = "0004" + "6742c01f" + "0004" + "68ce3c80";
    static final String PROOF_123456_HEX = "5cbfc77e7c76a83d7bdc79d33dd1781f24fed8a1dbb7414ff0667a5d09aee2cf";
    static final String PROOF_654321_HEX = "38f1dc92d122d6acc3e893e4fa2645092be1d92e608f32d57091eda1725935c0";

    private static final long SID = 0x1122334455667788L;
    private static int passed;
    private static final List<String> failures = new ArrayList<>();

    public static void main(String[] args) throws Exception {
        run("ping frame matches shared vector", ProtocolAndReassemblerTest::pingFrameVector);
        run("hello payload matches shared vector", ProtocolAndReassemblerTest::helloVector);
        run("auth ok payload matches shared vector", ProtocolAndReassemblerTest::authOkVector);
        run("udp header matches shared vector", ProtocolAndReassemblerTest::udpHeaderVector);
        run("video config matches shared vector", ProtocolAndReassemblerTest::videoConfigVector);
        run("touch input payloads match shared vectors", ProtocolAndReassemblerTest::inputVectors);
        run("audio capability and control payloads", ProtocolAndReassemblerTest::audioVectors);
        run("input lock capability and payloads match shared vectors", ProtocolAndReassemblerTest::inputLockVectors);
        run("swipe tracking capability and payloads match shared vectors", ProtocolAndReassemblerTest::swipeTrackVectors);
        run("small payload encodings", ProtocolAndReassemblerTest::smallPayloads);
        run("hmac proof matches shared vectors", ProtocolAndReassemblerTest::hmacVectors);
        run("pin validation", ProtocolAndReassemblerTest::pinValidation);
        run("remote secret, host normalization, and private/overlay checks", ProtocolAndReassemblerTest::remoteValidation);
        run("wss endpoint parsing and tunnel secret validation", ProtocolAndReassemblerTest::tunnelEndpointValidation);
        run("reader survives byte-by-byte reads and timeouts", ProtocolAndReassemblerTest::readerPartialReads);
        run("reader rejects corrupt headers before buffering", ProtocolAndReassemblerTest::readerRejectsCorrupt);
        run("reader bounds tcp video frames separately", ProtocolAndReassemblerTest::readerVideoBound);
        run("reader reports eof mid-frame", ProtocolAndReassemblerTest::readerEof);
        run("fragmenter matches swift PacketFragmenter", ProtocolAndReassemblerTest::fragmenterParity);
        run("annex-b parameter set extraction", ProtocolAndReassemblerTest::parameterSets);
        run("out-of-order fragments assemble", ProtocolAndReassemblerTest::outOfOrderFragments);
        run("gap drops frame and waits for keyframe", ProtocolAndReassemblerTest::gapDetection);
        run("whole missing frame is a gap", ProtocolAndReassemblerTest::missingWholeFrame);
        run("stale and duplicate fragments are ignored", ProtocolAndReassemblerTest::staleAndDuplicates);
        run("wrong session is ignored", ProtocolAndReassemblerTest::wrongSession);
        run("corrupt datagrams rejected without exceptions", ProtocolAndReassemblerTest::corruptDatagrams);
        run("inactivity timeout drops incomplete frame", ProtocolAndReassemblerTest::inactivityTimeout);
        run("frame sequence wraps around", ProtocolAndReassemblerTest::sequenceWrap);
        run("reset after session change", ProtocolAndReassemblerTest::resetForNewSession);

        System.out.println();
        if (failures.isEmpty()) {
            System.out.println("OK: " + passed + " tests passed");
        } else {
            System.out.println("FAILED: " + failures.size() + " of " + (passed + failures.size()));
            for (String failure : failures) System.out.println("  - " + failure);
            System.exit(1);
        }
    }

    // ---- Protocol parity ----

    static void pingFrameVector() throws Exception {
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_PING, Protocol.encodePing(0x0102030405060708L)), PING_FRAME_HEX, "ping frame");
        assertEq(Protocol.decodePing(fromHex("0102030405060708"), 8), 0x0102030405060708L, "ping decode");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_DISCONNECT, null), "544d010c00000000", "empty payload frame");
    }

    static void helloVector() {
        assertHex(Protocol.encodeHello(50000, 1280, 800, 60, 2500, Protocol.TRANSPORT_UDP, Protocol.CAP_TOUCH_INPUT),
                HELLO_PAYLOAD_HEX, "hello");
    }

    static void authOkVector() throws Exception {
        byte[] payload = fromHex(AUTH_OK_PAYLOAD_HEX);
        Protocol.AuthOk ok = Protocol.decodeAuthOk(payload, payload.length);
        assertEq(ok.sessionId, SID, "sessionId");
        assertEq(ok.width, 1280, "width");
        assertEq(ok.height, 800, "height");
        assertEq(ok.fps, 60, "fps");
        assertEq(ok.transport, Protocol.TRANSPORT_UDP, "transport");
        assertEq(ok.inputState, Protocol.INPUT_ACTIVE, "input state");
        byte[] older = fromHex(AUTH_OK_PAYLOAD_V1_HEX);
        assertEq(Protocol.decodeAuthOk(older, older.length).inputState, Protocol.INPUT_UNAVAILABLE, "older host: no touch");
        byte[] future = fromHex(AUTH_OK_PAYLOAD_V1_HEX + "09");
        assertEq(Protocol.decodeAuthOk(future, future.length).inputState, Protocol.INPUT_UNAVAILABLE, "unknown state");
        expectWireError(() -> Protocol.decodeAuthOk(payload, 13), "short auth ok");
        byte[] badTransport = payload.clone();
        badTransport[13] = 2;
        expectWireError(() -> Protocol.decodeAuthOk(badTransport, badTransport.length), "bad transport");
    }

    static void udpHeaderVector() {
        byte[] datagram = fromHex(UDP_HEADER_HEX);
        assertEq(datagram.length, Protocol.UDP_HEADER_SIZE, "header size");
        Protocol.VideoHeader header = new Protocol.VideoHeader();
        check(Protocol.decodeUdpHeader(datagram, datagram.length, header), "decodes");
        assertEq(header.flags, Protocol.FLAG_KEYFRAME | Protocol.FLAG_END_OF_FRAME, "flags");
        assertEq(header.sessionId, SID, "sessionId");
        assertEq(header.frameSeq, 0x0a0b0c0dL, "frameSeq");
        assertEq(header.fragIdx, 1, "fragIdx");
        assertEq(header.fragCount, 2, "fragCount");
        assertEq(header.ptsUs, 12345678L, "ptsUs");
        check(header.isKeyframe(), "keyframe flag");
    }

    static void videoConfigVector() throws Exception {
        byte[] payload = fromHex(VIDEO_CONFIG_HEX);
        Protocol.VideoConfig config = Protocol.decodeVideoConfig(payload, payload.length);
        assertHex(config.sps, "6742c01f", "sps");
        assertHex(config.pps, "68ce3c80", "pps");
        expectWireError(() -> Protocol.decodeVideoConfig(payload, payload.length - 1), "truncated pps");
        expectWireError(() -> Protocol.decodeVideoConfig(fromHex("0000000468ce3c80"), 8), "empty sps");
    }

    static void inputVectors() throws Exception {
        assertHex(Protocol.encodeInputPointer(Protocol.POINTER_DOWN, Protocol.BUTTON_LEFT, 0x8000, 0x4000),
                INPUT_POINTER_HEX, "pointer");
        assertHex(Protocol.encodeInputScroll(Protocol.SCROLL_BEGAN, -300, 1200, 0x1234, 0xABCD), INPUT_SCROLL_HEX, "scroll");
        assertHex(Protocol.encodeInputSwipe(3, Protocol.SWIPE_UP, 0x8000, 0x4000), INPUT_SWIPE_HEX, "swipe");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_INPUT_SWIPE, fromHex(INPUT_SWIPE_HEX)),
                "544d011000000006" + INPUT_SWIPE_HEX, "swipe frame");
        assertHex(Protocol.encodeInputMoveRel(-300, 1200), INPUT_MOVE_REL_HEX, "move rel");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_INPUT_MOVE_REL, fromHex(INPUT_MOVE_REL_HEX)),
                "544d011100000004" + INPUT_MOVE_REL_HEX, "move rel frame");
        assertEq(Protocol.encodeInputPointer(Protocol.POINTER_DOWN_HERE, Protocol.BUTTON_LEFT, 0, 0)[0] & 0xFF,
                Protocol.POINTER_DOWN_HERE, "down here");
        assertEq(Protocol.encodeInputPointer(Protocol.POINTER_UP_HERE, Protocol.BUTTON_RIGHT, 0, 0)[0] & 0xFF,
                Protocol.POINTER_UP_HERE, "up here");
        assertEq(Protocol.encodeInputPointer(Protocol.POINTER_DOWN_DRAG_HERE, Protocol.BUTTON_LEFT, 0, 0)[0] & 0xFF,
                Protocol.POINTER_DOWN_DRAG_HERE, "down drag here");
        assertEq(Protocol.encodeInputScroll(Protocol.SCROLL_BEGAN_AT_CURSOR, 0, 0, 0, 0)[0] & 0xFF,
                Protocol.SCROLL_BEGAN_AT_CURSOR, "scroll began at cursor");
        assertHex(Protocol.encodeInputText("halo", true), INPUT_TEXT_HEX, "input text");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_INPUT_TEXT, fromHex(INPUT_TEXT_HEX)),
                "544d011200000007" + INPUT_TEXT_HEX, "input text frame");
        assertHex(Protocol.encodeInputKey(Protocol.KEY_RETURN), INPUT_KEY_HEX, "input key");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_INPUT_KEY, fromHex(INPUT_KEY_HEX)),
                "544d011300000001" + INPUT_KEY_HEX, "input key frame");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_SHOW_KEYBOARD, null),
                "544d011400000000", "show keyboard frame");
        StringBuilder longEmoji = new StringBuilder();
        for (int i = 0; i < 1_100; i++) longEmoji.append("😀"); // 4400 UTF-8 bytes > 4096
        byte[] capped = Protocol.encodeInputText(longEmoji.toString(), false);
        int cappedLen = Protocol.u16(capped, 1);
        check(cappedLen == 4_096, "emoji text capped cleanly on 4-byte boundary: " + cappedLen);
        byte[] status = fromHex(INPUT_STATUS_HEX);
        assertEq(Protocol.decodeInputStatus(status, 1), Protocol.INPUT_NEEDS_PERMISSION, "status");
        assertEq(Protocol.decodeInputStatus(fromHex("03"), 1), Protocol.INPUT_DRY_RUN, "dry run");
        expectWireError(() -> Protocol.decodeInputStatus(status, 0), "empty status");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_INPUT_STATUS, status), "544d010f0000000101", "status frame");
        assertEq(Protocol.toInputPosition(-5f, 1280f), 0, "clamp low");
        assertEq(Protocol.toInputPosition(640f, 1280f), 32768, "middle");
        assertEq(Protocol.toInputPosition(1280f, 1280f), 65535, "right edge");
        assertEq(Protocol.toInputPosition(2000f, 1280f), 65535, "clamp high");
    }

    static void audioVectors() throws Exception {
        assertHex(Protocol.encodeHello(50000, 1280, 800, 60, 2500, Protocol.TRANSPORT_UDP,
                Protocol.CAP_TOUCH_INPUT | Protocol.CAP_AUDIO), HELLO_PAYLOAD_AUDIO_HEX, "hello with audio");
        byte[] ok16 = fromHex(AUTH_OK_PAYLOAD_AUDIO_HEX);
        Protocol.AuthOk parsed = Protocol.decodeAuthOk(ok16, ok16.length);
        assertEq(parsed.inputState, Protocol.INPUT_ACTIVE, "input active");
        assertEq(parsed.audioState, Protocol.AUDIO_OFF, "audio off");
        byte[] ok15 = fromHex(AUTH_OK_PAYLOAD_HEX);
        assertEq(Protocol.decodeAuthOk(ok15, ok15.length).audioState, Protocol.AUDIO_UNAVAILABLE, "older host audioState");
        byte[] okBadAudio = fromHex(AUTH_OK_PAYLOAD_V1_HEX + "0209");
        assertEq(Protocol.decodeAuthOk(okBadAudio, okBadAudio.length).audioState, Protocol.AUDIO_UNAVAILABLE, "unknown audioState");
        assertHex(Protocol.encodeSetAudio(true), "01", "set audio on");
        assertHex(Protocol.encodeSetAudio(false), "00", "set audio off");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_SET_AUDIO, Protocol.encodeSetAudio(true)),
                "544d01150000000101", "set audio frame");
        assertEq(Protocol.decodeAudioStatus(fromHex("02"), 1), Protocol.AUDIO_ACTIVE, "audio status active");
        assertEq(Protocol.decodeAudioStatus(fromHex("01"), 1), Protocol.AUDIO_OFF, "audio status off");
        assertEq(Protocol.decodeAudioStatus(fromHex("09"), 1), Protocol.AUDIO_UNAVAILABLE, "unknown audio status");
        expectWireError(() -> Protocol.decodeAudioStatus(fromHex("01"), 0), "empty audio status");
    }

    static void inputLockVectors() throws Exception {
        // Same bytes as Vectors.helloPayloadLockHex / setInputLockOnHex / inputLockStatusHex in the Swift tests.
        assertHex(Protocol.encodeHello(50000, 1280, 800, 60, 2500, Protocol.TRANSPORT_UDP,
                Protocol.CAP_TOUCH_INPUT | Protocol.CAP_AUDIO | Protocol.CAP_INPUT_LOCK), HELLO_PAYLOAD_V1_HEX + "0b", "hello with lock");
        assertHex(Protocol.encodeSetInputLock(true), "01", "set input lock on");
        assertHex(Protocol.encodeSetInputLock(false), "00", "set input lock off");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_SET_INPUT_LOCK, Protocol.encodeSetInputLock(true)),
                "544d01180000000101", "set input lock frame");
        int[] status = Protocol.decodeInputLockStatus(fromHex("0102"), 2);
        assertEq(status[0], Protocol.LOCK_UNLOCKED, "unlocked");
        assertEq(status[1], Protocol.LOCK_REASON_MAC_SHORTCUT, "by Ctrl+C");
        int[] noReason = Protocol.decodeInputLockStatus(fromHex("02"), 1);
        assertEq(noReason[0], Protocol.LOCK_LOCKED, "locked");
        assertEq(noReason[1], Protocol.LOCK_REASON_NONE, "missing reason reads as none");
        int[] unknown = Protocol.decodeInputLockStatus(fromHex("09ff"), 2);
        assertEq(unknown[0], Protocol.LOCK_UNAVAILABLE, "unknown state");
        assertEq(unknown[1], Protocol.LOCK_REASON_NONE, "unknown reason");
        check(Protocol.isLocked(Protocol.LOCK_LOCKED_KEYBOARD_OPEN), "keyboard-open still counts as locked");
        check(!Protocol.isLocked(Protocol.LOCK_UNLOCKED), "unlocked is not locked");
        expectWireError(() -> Protocol.decodeInputLockStatus(fromHex("01"), 0), "empty lock status");
    }

    static void swipeTrackVectors() throws Exception {
        // Same bytes as Vectors.helloPayloadSwipeHex / inputSwipeTrackHex / inputFeaturesHex in the Swift tests.
        assertHex(Protocol.encodeHello(50000, 1280, 800, 60, 2500, Protocol.TRANSPORT_UDP,
                Protocol.CAP_TOUCH_INPUT | Protocol.CAP_AUDIO | Protocol.CAP_INPUT_LOCK | Protocol.CAP_SWIPE_TRACKING),
                HELLO_PAYLOAD_V1_HEX + "1b", "hello with swipe tracking");
        assertHex(Protocol.encodeInputSwipeTrack(Protocol.SWIPE_TRACK_ENDED, Protocol.SWIPE_AXIS_HORIZONTAL, -32768, 65536, 0x8000, 0x4000),
                "03" + "01" + "ffff8000" + "00010000" + "8000" + "4000", "ended horizontal swipe");
        assertHex(Protocol.encodeControlFrame(Protocol.MSG_INPUT_SWIPE_TRACK,
                Protocol.encodeInputSwipeTrack(Protocol.SWIPE_TRACK_BEGAN, Protocol.SWIPE_AXIS_VERTICAL, 100, 0, 1, 2)),
                "544d011a0000000e" + "0102" + "00000064" + "00000000" + "0001" + "0002", "swipe track frame");
        assertEq(Protocol.decodeInputFeatures(fromHex("01"), 1), Protocol.FEATURE_SWIPE_TRACKING, "features");
        check((Protocol.decodeInputFeatures(fromHex("ff"), 1) & Protocol.FEATURE_SWIPE_TRACKING) != 0, "unknown bits kept");
        expectWireError(() -> Protocol.decodeInputFeatures(fromHex("01"), 0), "empty features");
        // A host's INPUT_FEATURES frame reaches the client instead of being refused as unknown.
        Protocol.ControlFrameReader reader = new Protocol.ControlFrameReader(new ByteArrayInputStream(fromHex("544d011b00000001" + "01")));
        assertEq(reader.read(), Protocol.MSG_INPUT_FEATURES, "features frame accepted");
    }

    static void smallPayloads() throws Exception {
        assertHex(Protocol.encodeRequestIdr(42), "0000002a", "request idr");
        assertHex(Protocol.encodeRequestIdr(0xFFFFFFFFL), "ffffffff", "request idr max");
        assertHex(Protocol.encodeUpdateParams(30, 1500), "1e05dc", "update params");
        assertEq(Protocol.decodeAuthFail(new byte[] {4}, 1), Protocol.AUTH_FAIL_RATE_LIMITED, "auth fail reason");
        expectWireError(() -> Protocol.decodeAuthFail(new byte[0], 0), "empty auth fail");
        assertEq(Protocol.authFailName(Protocol.AUTH_FAIL_BAD_PIN), "BAD_PIN", "auth fail name");
    }

    static void hmacVectors() {
        byte[] nonce = new byte[32];
        for (int i = 0; i < 32; i++) nonce[i] = (byte) i;
        assertHex(Protocol.computeAuthProof("123456", nonce), PROOF_123456_HEX, "pin 123456");
        assertHex(Protocol.computeAuthProof("654321", nonce), PROOF_654321_HEX, "pin 654321");
    }

    static void pinValidation() {
        check(Protocol.isValidPin("000000"), "000000");
        check(Protocol.isValidPin("123456"), "123456");
        check(!Protocol.isValidPin("12345"), "too short");
        check(!Protocol.isValidPin("1234567"), "too long");
        check(!Protocol.isValidPin("12a456"), "letter");
        check(!Protocol.isValidPin("１２３４５６"), "full-width digits");
        check(!Protocol.isValidPin(null), "null");
    }

    static void remoteValidation() {
        check(Protocol.isValidSecret("123456"), "6-digit pin");
        check(Protocol.isValidSecret("revdesk-rumah-aman-2026"), "passphrase");
        check(Protocol.isValidSecret("123456789012"), "12-char passphrase");
        check(!Protocol.isValidSecret("1234567"), "7 chars invalid");
        check(!Protocol.isValidSecret("short-pass"), "10 chars invalid");
        check(!Protocol.isValidSecret("١٢٣٤٥٦"), "6 non-ASCII digits invalid");
        check(!Protocol.isValidSecret("valid-prefix\nnewline"), "newline rejected");
        check(!Protocol.isValidSecret("valid-prefix\0nul"), "nul rejected");
        StringBuilder tooLong = new StringBuilder();
        for (int i = 0; i < 129; i++) tooLong.append('a');
        check(!Protocol.isValidSecret(tooLong.toString()), "129 bytes rejected");

        assertEq(Protocol.normalizeHost("  [fd00::1]  "), "fd00::1", "ipv6 bracket strip");
        assertEq(Protocol.normalizeHost("192.168.1.7"), "192.168.1.7", "ipv4 unchanged");

        check(Protocol.isPrivateOrOverlayAddress("192.168.1.7"), "rfc1918 192.168");
        check(Protocol.isPrivateOrOverlayAddress("10.147.17.5"), "zerotier/rfc1918 10");
        check(Protocol.isPrivateOrOverlayAddress("172.16.5.2"), "rfc1918 172.16");
        check(Protocol.isPrivateOrOverlayAddress("100.64.0.1"), "cgnat start");
        check(Protocol.isPrivateOrOverlayAddress("100.127.255.254"), "cgnat end");
        check(Protocol.isPrivateOrOverlayAddress("[fd12:3456::1]"), "ipv6 ULA");
        check(Protocol.isPrivateOrOverlayAddress("fe80::1"), "ipv6 link-local");
        check(Protocol.isPrivateOrOverlayAddress("macbook.local"), "hostname allowed");
        check(!Protocol.isPrivateOrOverlayAddress("1.1.1.1"), "public ipv4 flagged");
        check(!Protocol.isPrivateOrOverlayAddress("100.63.255.255"), "below cgnat flagged");
        check(!Protocol.isPrivateOrOverlayAddress("100.128.0.1"), "above cgnat flagged");
        check(!Protocol.isPrivateOrOverlayAddress("172.32.0.1"), "above 172.31 flagged");
        check(!Protocol.isPrivateOrOverlayAddress("2404:c0:2c23::1"), "public ipv6 flagged");

        assertEq(Protocol.MIN_BITRATE_KBPS, 500, "min bitrate 500 kbps");
    }

    static void tunnelEndpointValidation() {
        Protocol.Endpoint lan = Protocol.parseEndpoint("192.168.1.7", 47910);
        check(lan != null && !lan.useWebSocket, "lan not ws");
        assertEq(lan.host, "192.168.1.7", "lan host");
        assertEq(lan.port, 47910, "lan port");

        Protocol.Endpoint v6 = Protocol.parseEndpoint("[fd00::1]", 47910);
        check(v6 != null && !v6.useWebSocket, "ipv6 not ws");
        assertEq(v6.host, "fd00::1", "ipv6 host");

        Protocol.Endpoint wss = Protocol.parseEndpoint("  WSS://revdesk.example.com  ", 47910);
        check(wss != null && wss.useWebSocket && wss.secure, "wss parsed");
        assertEq(wss.host, "revdesk.example.com", "wss host");
        assertEq(wss.port, 443, "wss default port");
        assertEq(wss.path, "/", "wss default path");
        assertEq(wss.displayHost(), "wss://revdesk.example.com", "wss display");

        Protocol.Endpoint custom = Protocol.parseEndpoint("wss://sub.domain.test:8443/ws/revdesk?v=1", 47910);
        check(custom != null && custom.useWebSocket && custom.secure, "custom wss");
        assertEq(custom.host, "sub.domain.test", "custom host");
        assertEq(custom.port, 8443, "custom port");
        assertEq(custom.path, "/ws/revdesk?v=1", "custom path");
        assertEq(custom.displayHost(), "wss://sub.domain.test:8443/ws/revdesk?v=1", "custom display");

        Protocol.Endpoint loopV4 = Protocol.parseEndpoint("ws://127.0.0.1:47911", 47910);
        check(loopV4 != null && loopV4.useWebSocket && !loopV4.secure, "loopback ws ok");
        assertEq(loopV4.host, "127.0.0.1", "loopback host");
        assertEq(loopV4.port, 47911, "loopback port");

        Protocol.Endpoint loopV6 = Protocol.parseEndpoint("ws://[::1]:47911/x", 47910);
        check(loopV6 != null && loopV6.useWebSocket && !loopV6.secure, "loopback ipv6 ok");
        assertEq(loopV6.host, "::1", "loopback ipv6 host");
        assertEq(loopV6.port, 47911, "loopback ipv6 port");
        assertEq(loopV6.path, "/x", "loopback ipv6 path");

        check(Protocol.parseEndpoint("ws://localhost:47911", 47910) != null, "localhost ws ok");
        check(Protocol.parseEndpoint("ws://example.com", 47910) == null, "public ws rejected");
        check(Protocol.parseEndpoint("ws://1.2.3.4:47911", 47910) == null, "public ip ws rejected");
        check(Protocol.parseEndpoint("http://revdesk.example.com", 47910) == null, "http rejected");
        check(Protocol.parseEndpoint("wss://user:pass@revdesk.example.com", 47910) == null, "userinfo rejected");
        check(Protocol.parseEndpoint("wss://revdesk.example.com:99999", 47910) == null, "port range rejected");
        check(Protocol.parseEndpoint("wss://revdesk.example.com/a\r\nX-Inject: 1", 47910) == null, "CRLF in path rejected");
        check(Protocol.parseEndpoint("wss://revdesk.example.com/has space", 47910) == null, "space in path rejected");
        check(Protocol.parseEndpoint("wss://bad host.example.com/ws", 47910) == null, "space in host rejected");
        check(Protocol.parseEndpoint("wss://evil.com\\@good.com/ws", 47910) == null, "backslash in authority rejected");

        check(!Protocol.isValidTunnelSecret("123456"), "6-digit pin rejected for tunnel");
        check(!Protocol.isValidTunnelSecret("short-pass"), "short pass rejected");
        check(Protocol.isValidTunnelSecret("revdesk-cafe-2026"), "strong passphrase accepted");
        assertEq(Protocol.MAX_WS_MESSAGE_BYTES, 2 * 1_024 * 1_024, "2MB cap");
    }

    // ---- ControlFrameReader ----

    /** Returns one byte per read and throws a socket timeout before every other byte. */
    static final class TrickleStream extends InputStream {
        private final byte[] data;
        private int position;
        private boolean timeoutNext = true;

        TrickleStream(byte[] data) { this.data = data; }

        @Override public int read() throws IOException {
            byte[] one = new byte[1];
            return read(one, 0, 1) < 0 ? -1 : one[0] & 0xFF;
        }

        @Override public int read(byte[] buffer, int offset, int length) throws IOException {
            if (length == 0) return 0;
            if (timeoutNext) {
                timeoutNext = false;
                throw new SocketTimeoutException("tick");
            }
            timeoutNext = true;
            if (position >= data.length) return -1;
            buffer[offset] = data[position++];
            return 1;
        }
    }

    static void readerPartialReads() throws Exception {
        ByteArrayOutputStream stream = new ByteArrayOutputStream();
        stream.write(Protocol.encodeControlFrame(Protocol.MSG_PING, Protocol.encodePing(77)));
        stream.write(Protocol.encodeControlFrame(Protocol.MSG_CHALLENGE, new byte[32]));
        stream.write(Protocol.encodeControlFrame(Protocol.MSG_DISCONNECT, null));
        Protocol.ControlFrameReader reader = new Protocol.ControlFrameReader(new TrickleStream(stream.toByteArray()));

        List<Integer> types = new ArrayList<>();
        int timeouts = 0;
        while (types.size() < 3) {
            try {
                int type = reader.read();
                types.add(type);
                if (type == Protocol.MSG_PING) assertEq(Protocol.decodePing(reader.payload(), reader.payloadLength()), 77L, "ping payload");
                if (type == Protocol.MSG_CHALLENGE) assertEq(reader.payloadLength(), 32, "challenge length");
                if (type == Protocol.MSG_DISCONNECT) assertEq(reader.payloadLength(), 0, "disconnect length");
            } catch (SocketTimeoutException expected) {
                timeouts++;
            }
        }
        assertEq(types, Arrays.asList(Protocol.MSG_PING, Protocol.MSG_CHALLENGE, Protocol.MSG_DISCONNECT), "types");
        check(timeouts > 50, "timeouts happened mid-frame");
    }

    static void readerRejectsCorrupt() {
        // Header only, claiming 65_537 bytes: rejected without reading (or waiting for) the payload.
        byte[] oversized = fromHex("544d0109" + "00010001");
        expectWireErrorKind(oversized, Protocol.WireFormatException.TOO_LARGE, "oversized control frame");
        expectWireErrorKind(fromHex("00"), Protocol.WireFormatException.INVALID_MAGIC, "bad first magic byte alone");
        expectWireErrorKind(fromHex("544d0209" + "00000000"), Protocol.WireFormatException.UNSUPPORTED_VERSION, "version 2");
        expectWireErrorKind(fromHex("544d0130" + "00000000"), Protocol.WireFormatException.UNKNOWN_TYPE, "type 0x30");
        expectWireErrorKind(fromHex("544d0100" + "00000000"), Protocol.WireFormatException.UNKNOWN_TYPE, "type 0x00");
        expectWireErrorKind(fromHex("544d0109" + "80000000"), Protocol.WireFormatException.TOO_LARGE, "negative as int");
    }

    static void readerVideoBound() throws Exception {
        byte[] payload = new byte[70_000];
        payload[69_999] = 9;
        byte[] frame = Protocol.encodeControlFrame(Protocol.MSG_TCP_VIDEO_FRAME, payload);
        Protocol.ControlFrameReader reader = new Protocol.ControlFrameReader(new ByteArrayInputStream(frame));
        assertEq(reader.read(), Protocol.MSG_TCP_VIDEO_FRAME, "video type");
        assertEq(reader.payloadLength(), 70_000, "video length");
        assertEq(reader.payload()[69_999], (byte) 9, "last byte");

        long tooBig = Protocol.MAX_TCP_VIDEO_PAYLOAD + 1L;
        byte[] header = fromHex(String.format("544d010b%08x", tooBig));
        expectWireErrorKind(header, Protocol.WireFormatException.TOO_LARGE, "video above frame bound");
    }

    static void readerEof() throws Exception {
        byte[] full = Protocol.encodeControlFrame(Protocol.MSG_PING, Protocol.encodePing(1));
        Protocol.ControlFrameReader reader = new Protocol.ControlFrameReader(new ByteArrayInputStream(Arrays.copyOf(full, 11)));
        try {
            reader.read();
            fail("expected EOFException");
        } catch (EOFException expected) {
            // ok
        }
    }

    // ---- Fragmenter / Annex-B ----

    static void fragmenterParity() {
        byte[][] one = Protocol.fragment(new byte[Protocol.MAX_UDP_PAYLOAD], Protocol.MAX_UDP_PAYLOAD, SID, 7, 99, true);
        assertEq(one.length, 1, "exactly one payload fits one datagram");
        assertEq(one[0].length, Protocol.MAX_UDP_DATAGRAM, "datagram is 1200 bytes");

        byte[][] two = Protocol.fragment(new byte[Protocol.MAX_UDP_PAYLOAD + 1], Protocol.MAX_UDP_PAYLOAD + 1, SID, 7, 99, false);
        assertEq(two.length, 2, "one byte over splits");
        assertEq(two[0].length, Protocol.MAX_UDP_DATAGRAM, "first full");
        assertEq(two[1].length, Protocol.UDP_HEADER_SIZE + 1, "second has one byte");
        Protocol.VideoHeader header = new Protocol.VideoHeader();
        check(header.parseUdp(two[0], two[0].length), "first parses");
        assertEq(header.flags, 0, "P-frame first fragment flags");
        check(header.parseUdp(two[1], two[1].length), "second parses");
        assertEq(header.flags, Protocol.FLAG_END_OF_FRAME, "last fragment flags");
        assertEq(header.fragIdx, 1, "fragIdx");
        assertEq(header.fragCount, 2, "fragCount");

        byte[][] key = Protocol.fragment(new byte[3000], 3000, SID, 8, 99, true);
        for (int i = 0; i < key.length; i++) {
            check(header.parseUdp(key[i], key[i].length), "key fragment parses");
            assertEq(header.flags & Protocol.FLAG_KEYFRAME, Protocol.FLAG_KEYFRAME, "keyframe flag on every fragment");
            assertEq((header.flags & Protocol.FLAG_END_OF_FRAME) != 0, i == key.length - 1, "end flag only on last");
        }

        assertEq(Protocol.fragment(new byte[0], 0, SID, 1, 1, true).length, 0, "empty frame");
        assertEq(Protocol.fragment(new byte[Protocol.MAX_FRAME_BYTES + 1], Protocol.MAX_FRAME_BYTES + 1, SID, 1, 1, true).length, 0, "oversized frame");
        assertEq(Protocol.MAX_FRAME_BYTES, 1_200_128, "max frame bytes");
        assertEq(Protocol.MAX_TCP_VIDEO_PAYLOAD, 1_200_141, "max tcp video payload");
    }

    static void parameterSets() {
        byte[] keyframe = fromHex("00000001" + "6742c01f" + "00000001" + "68ce3c80" + "000001" + "658884aa");
        byte[][] sets = Protocol.extractParameterSets(keyframe, keyframe.length);
        check(sets != null, "found sps/pps");
        assertHex(sets[0], "000000016742c01f", "csd-0 is Annex-B SPS");
        assertHex(sets[1], "0000000168ce3c80", "csd-1 is Annex-B PPS");
        byte[] pFrame = fromHex("00000001" + "419a2233");
        check(Protocol.extractParameterSets(pFrame, pFrame.length) == null, "P-frame has none");
        byte[] prefixed = new byte[13 + keyframe.length];
        System.arraycopy(keyframe, 0, prefixed, 13, keyframe.length);
        byte[][] fromOffset = Protocol.extractParameterSets(prefixed, 13, keyframe.length);
        check(fromOffset != null, "found at an offset (TCP frame header in front)");
        assertHex(fromOffset[0], "000000016742c01f", "SPS at offset");
        assertHex(fromOffset[1], "0000000168ce3c80", "PPS at offset");
        assertHex(Protocol.toAnnexB(fromHex("68ce3c80")), "0000000168ce3c80", "toAnnexB");
        assertEq(Protocol.nalType((byte) 0x65), 5, "IDR nal type");
    }

    // ---- FrameReassembler ----

    static byte[] pattern(int length, int seed) {
        byte[] data = new byte[length];
        for (int i = 0; i < length; i++) data[i] = (byte) (i * 7 + seed);
        return data;
    }

    static int feed(FrameReassembler r, byte[] datagram, long nowNs) {
        return r.feed(datagram, datagram.length, SID, nowNs);
    }

    static void deliverKeyframe(FrameReassembler r, long seq) {
        byte[][] fragments = Protocol.fragment(pattern(100, (int) seq), 100, SID, seq, seq * 1000, true);
        assertEq(feed(r, fragments[0], 0), FrameReassembler.FRAME_READY, "keyframe " + seq);
    }

    static void outOfOrderFragments() {
        FrameReassembler r = new FrameReassembler();
        int length = Protocol.MAX_UDP_PAYLOAD * 2 + 100;
        byte[] frame = pattern(length, 3);
        byte[][] fragments = Protocol.fragment(frame, length, SID, 5, 1000, true);
        assertEq(fragments.length, 3, "three fragments");
        check(r.isAwaitingKeyframe(), "starts awaiting a keyframe");
        assertEq(feed(r, fragments[2], 0), FrameReassembler.NONE, "idx 2");
        assertEq(feed(r, fragments[0], 0), FrameReassembler.NONE, "idx 0");
        assertEq(feed(r, fragments[1], 0), FrameReassembler.FRAME_READY, "ready exactly at idx 1");
        assertEq(r.frameLength(), length, "length");
        check(Arrays.equals(Arrays.copyOf(r.frameBuffer(), length), frame), "content restored");
        assertEq(r.frameSeq(), 5L, "seq");
        assertEq(r.framePtsUs(), 1000L, "pts");
        check(r.frameIsKeyframe(), "keyframe");
        check(!r.isAwaitingKeyframe(), "no longer awaiting");
        assertEq(r.lastCompletedSeq(), 5L, "last completed");
    }

    static void gapDetection() {
        FrameReassembler r = new FrameReassembler();
        deliverKeyframe(r, 5);
        byte[][] six = Protocol.fragment(pattern(2000, 6), 2000, SID, 6, 6000, false);
        byte[][] seven = Protocol.fragment(pattern(2000, 7), 2000, SID, 7, 7000, false);
        assertEq(feed(r, six[0], 0), FrameReassembler.NONE, "frame 6 starts");
        assertEq(feed(r, seven[0], 0), FrameReassembler.GAP_DETECTED, "frame 7 while 6 incomplete");
        check(r.needsIdr(), "needs IDR");
        check(r.isAwaitingKeyframe(), "awaiting keyframe");
        assertEq(r.gapCount(), 1L, "gap count");
        assertEq(feed(r, seven[1], 0), FrameReassembler.IGNORED_AWAITING_KEYFRAME, "rest of P-frame 7 ignored");
        assertEq(feed(r, six[1], 0), FrameReassembler.STALE, "late fragment of dropped 6");
        byte[] eight = Protocol.fragment(pattern(50, 8), 50, SID, 8, 8000, false)[0];
        assertEq(feed(r, eight, 0), FrameReassembler.IGNORED_AWAITING_KEYFRAME, "whole P-frame 8 ignored");
        r.clearNeedsIdr();
        check(!r.needsIdr(), "IDR request consumed");

        byte[][] nine = Protocol.fragment(pattern(2000, 9), 2000, SID, 9, 9000, true);
        assertEq(feed(r, nine[1], 0), FrameReassembler.NONE, "keyframe 9 starts (no new gap while awaiting)");
        assertEq(feed(r, nine[0], 0), FrameReassembler.FRAME_READY, "keyframe 9 completes");
        check(!r.isAwaitingKeyframe(), "recovered");
        assertEq(r.gapCount(), 1L, "still one gap");
        byte[] ten = Protocol.fragment(pattern(50, 10), 50, SID, 10, 10000, false)[0];
        assertEq(feed(r, ten, 0), FrameReassembler.FRAME_READY, "P-frames flow again");
    }

    static void missingWholeFrame() {
        FrameReassembler r = new FrameReassembler();
        deliverKeyframe(r, 10);
        byte[] twelve = Protocol.fragment(pattern(50, 12), 50, SID, 12, 12000, false)[0];
        assertEq(feed(r, twelve, 0), FrameReassembler.GAP_DETECTED, "frame 11 never arrived");
        check(r.needsIdr(), "needs IDR");
        check(r.isAwaitingKeyframe(), "awaiting keyframe");
        assertEq(r.lastCompletedSeq(), 10L, "frame 12 not delivered");
    }

    static void staleAndDuplicates() {
        FrameReassembler r = new FrameReassembler();
        deliverKeyframe(r, 20);
        byte[] nineteen = Protocol.fragment(pattern(50, 19), 50, SID, 19, 19000, true)[0];
        assertEq(feed(r, nineteen, 0), FrameReassembler.STALE, "older frame");
        byte[] twenty = Protocol.fragment(pattern(100, 20), 100, SID, 20, 20000, true)[0];
        assertEq(feed(r, twenty, 0), FrameReassembler.STALE, "completed frame again");
        byte[][] next = Protocol.fragment(pattern(2000, 21), 2000, SID, 21, 21000, false);
        assertEq(feed(r, next[0], 0), FrameReassembler.NONE, "first fragment");
        assertEq(feed(r, next[0], 0), FrameReassembler.NONE, "duplicate fragment ignored");
        assertEq(feed(r, next[1], 0), FrameReassembler.FRAME_READY, "completes once");
        assertEq(r.staleCount(), 2L, "stale count");
    }

    static void wrongSession() {
        FrameReassembler r = new FrameReassembler();
        byte[] foreign = Protocol.fragment(pattern(50, 1), 50, 0x99L, 1, 1, true)[0];
        assertEq(r.feed(foreign, foreign.length, SID, 0), FrameReassembler.WRONG_SESSION, "foreign session");
        check(r.isAwaitingKeyframe(), "state untouched");
        assertEq(r.lastCompletedSeq(), -1L, "nothing completed");
    }

    static byte[] header(int version, int flags, long sessionId, long seq, int fragIdx, int fragCount, int payloadLength) {
        byte[] datagram = new byte[Protocol.UDP_HEADER_SIZE + payloadLength];
        datagram[0] = 0x54;
        datagram[1] = 0x56;
        datagram[2] = (byte) version;
        datagram[3] = (byte) flags;
        Protocol.putU64(datagram, 4, sessionId);
        Protocol.putU32(datagram, 12, seq);
        Protocol.putU16(datagram, 16, fragIdx);
        Protocol.putU16(datagram, 18, fragCount);
        Protocol.putU64(datagram, 20, 1);
        return datagram;
    }

    static void corruptDatagrams() {
        FrameReassembler r = new FrameReassembler();
        int key = Protocol.FLAG_KEYFRAME | Protocol.FLAG_END_OF_FRAME;
        List<byte[]> bad = new ArrayList<>();
        bad.add(header(1, key, SID, 1, 0, 0, 10));                          // fragCount == 0
        bad.add(header(1, key, SID, 1, 0, Protocol.MAX_FRAGMENTS + 1, 10)); // fragCount > max
        bad.add(header(1, key, SID, 1, 2, 2, 10));                          // fragIdx >= fragCount
        bad.add(header(1, key, SID, 1, 0, 2, 10));                          // non-last fragment not full
        bad.add(header(1, key, SID, 1, 0, 1, 0));                           // empty last fragment
        bad.add(header(2, key, SID, 1, 0, 1, 10));                          // wrong version
        bad.add(new byte[Protocol.UDP_HEADER_SIZE - 1]);                     // truncated header
        bad.add(header(1, key, SID, 1, 0, 1, Protocol.MAX_UDP_DATAGRAM));   // datagram above 1200
        byte[] badMagic = header(1, key, SID, 1, 0, 1, 10);
        badMagic[1] = 0x4D;
        bad.add(badMagic);
        for (int i = 0; i < bad.size(); i++) {
            byte[] datagram = bad.get(i);
            try {
                assertEq(r.feed(datagram, datagram.length, SID, 0), FrameReassembler.INVALID, "corrupt #" + i);
            } catch (RuntimeException e) {
                fail("corrupt #" + i + " threw " + e);
            }
        }
        // A length larger than the array itself must not throw either.
        assertEq(r.feed(new byte[40], 41, SID, 0), FrameReassembler.INVALID, "length beyond array");

        // Frame bound: a reassembler limited to 2000 bytes / 4 fragments.
        FrameReassembler small = new FrameReassembler(2000, 4);
        byte[] overBound = header(1, key, SID, 1, 1, 2, 1000);              // would end at 2172 > 2000
        assertEq(small.feed(overBound, overBound.length, SID, 0), FrameReassembler.INVALID, "beyond maxFrameBytes");
        byte[] tooMany = header(1, key, SID, 1, 4, 5, 10);
        assertEq(small.feed(tooMany, tooMany.length, SID, 0), FrameReassembler.INVALID, "beyond maxFragments");
        assertEq(r.invalidCount(), (long) bad.size() + 1, "invalid count");
        check(r.isAwaitingKeyframe() && r.lastCompletedSeq() == -1, "state untouched by garbage");
    }

    static void inactivityTimeout() {
        FrameReassembler r = new FrameReassembler();
        deliverKeyframe(r, 30);
        byte[][] next = Protocol.fragment(pattern(2000, 31), 2000, SID, 31, 31000, false);
        long t0 = 1_000_000_000L;
        assertEq(feed(r, next[0], t0), FrameReassembler.NONE, "first fragment");
        check(!r.checkTimeout(t0 + 59_000_000L), "59 ms of silence is fine");
        check(r.checkTimeout(t0 + 61_000_000L), "61 ms of silence drops the frame");
        check(r.needsIdr() && r.isAwaitingKeyframe(), "IDR needed after timeout");
        check(!r.checkTimeout(t0 + 200_000_000L), "nothing left to drop");
        assertEq(feed(r, next[1], t0 + 70_000_000L), FrameReassembler.STALE, "late tail of dropped frame");
    }

    static void sequenceWrap() {
        FrameReassembler r = new FrameReassembler();
        deliverKeyframe(r, 0xFFFFFFFFL);
        byte[] zero = Protocol.fragment(pattern(50, 0), 50, SID, 0, 1, false)[0];
        assertEq(feed(r, zero, 0), FrameReassembler.FRAME_READY, "seq 0 follows 0xFFFFFFFF");
        byte[] old = Protocol.fragment(pattern(50, 1), 50, SID, 0xFFFFFFFEL, 1, true)[0];
        assertEq(feed(r, old, 0), FrameReassembler.STALE, "0xFFFFFFFE is older than 0");
    }

    static void resetForNewSession() {
        FrameReassembler r = new FrameReassembler();
        deliverKeyframe(r, 40);
        r.reset();
        check(r.isAwaitingKeyframe(), "awaiting again");
        assertEq(r.lastCompletedSeq(), -1L, "history cleared");
        byte[] pFrame = Protocol.fragment(pattern(50, 3), 50, SID, 3, 1, false)[0];
        assertEq(feed(r, pFrame, 0), FrameReassembler.IGNORED_AWAITING_KEYFRAME, "P-frame before first keyframe");
        deliverKeyframe(r, 4);
    }

    // ---- Mini test framework ----

    interface TestBody { void run() throws Exception; }

    interface ThrowingCall { void run() throws Exception; }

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

    static void fail(String message) { throw new AssertionError(message); }

    static void check(boolean condition, String message) {
        if (!condition) fail(message);
    }

    static void assertEq(Object actual, Object expected, String message) {
        if (actual == null ? expected != null : !actual.equals(expected)) {
            fail(message + ": expected <" + expected + "> but was <" + actual + ">");
        }
    }

    static void assertHex(byte[] actual, String expectedHex, String message) {
        assertEq(hex(actual), expectedHex, message);
    }

    static void expectWireError(ThrowingCall call, String message) {
        try {
            call.run();
        } catch (Protocol.WireFormatException expected) {
            return;
        } catch (Exception e) {
            fail(message + ": wrong exception " + e);
        }
        fail(message + ": expected WireFormatException");
    }

    static void expectWireErrorKind(byte[] stream, int kind, String message) {
        Protocol.ControlFrameReader reader = new Protocol.ControlFrameReader(new ByteArrayInputStream(stream));
        try {
            reader.read();
        } catch (Protocol.WireFormatException e) {
            assertEq(e.kind, kind, message + " (kind)");
            return;
        } catch (IOException e) {
            fail(message + ": wrong exception " + e);
        }
        fail(message + ": expected WireFormatException");
    }

    static String hex(byte[] bytes) {
        StringBuilder sb = new StringBuilder();
        for (byte b : bytes) sb.append(String.format("%02x", b & 0xFF));
        return sb.toString();
    }

    static byte[] fromHex(String hex) {
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) out[i] = (byte) Integer.parseInt(hex.substring(i * 2, i * 2 + 2), 16);
        return out;
    }

    private ProtocolAndReassemblerTest() {}
}
