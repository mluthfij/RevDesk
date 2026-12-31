package com.revdesk.client;

import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * Wire protocol v1, kept byte-for-byte identical to mac-host/Sources/RevDeskCore/Protocol.swift.
 * All multi-byte integers are big-endian.
 *
 * <p>Pure Java (no android.*) so test.sh can exercise it on a desktop JVM.
 */
public final class Protocol {
    public static final byte TCP_MAGIC_0 = 0x54; // 'T'
    public static final byte TCP_MAGIC_1 = 0x4D; // 'M'
    public static final byte UDP_MAGIC_0 = 0x54; // 'T'
    public static final byte UDP_MAGIC_1 = 0x56; // 'V'
    public static final byte UDP_AUDIO_MAGIC_0 = 0x54; // 'T'
    public static final byte UDP_AUDIO_MAGIC_1 = 0x41; // 'A'
    public static final int VERSION = 1;

    public static final int TCP_HEADER_SIZE = 8;
    /** Upper bound for every control message except TCP_VIDEO_FRAME. */
    public static final int MAX_TCP_PAYLOAD = 65_536;
    public static final int UDP_HEADER_SIZE = 28;
    public static final int UDP_AUDIO_HEADER_SIZE = 12;
    /** Whole datagram, below the Wi-Fi MTU so IP never fragments. */
    public static final int MAX_UDP_DATAGRAM = 1_200;
    public static final int MAX_UDP_PAYLOAD = MAX_UDP_DATAGRAM - UDP_HEADER_SIZE; // 1172
    public static final int MAX_FRAGMENTS = 1_024;
    public static final int MAX_FRAME_BYTES = MAX_FRAGMENTS * MAX_UDP_PAYLOAD; // 1_200_128
    public static final int TCP_VIDEO_HEADER_SIZE = 13;
    public static final int MAX_TCP_VIDEO_PAYLOAD = TCP_VIDEO_HEADER_SIZE + MAX_FRAME_BYTES;
    public static final int MAX_WS_MESSAGE_BYTES = 2 * 1_024 * 1_024;

    public static final int DEFAULT_PORT = 47_910;
    /** DNS-SD type as NsdManager expects it (with the trailing dot). */
    public static final String SERVICE_TYPE = "_revdesk._tcp.";
    public static final long MIN_IDR_INTERVAL_NS = 150_000_000L;
    private static final byte[] AUTH_SUFFIX = "revdesk-v1".getBytes(StandardCharsets.UTF_8);

    public static final int DEFAULT_WIDTH = 1_280;
    public static final int DEFAULT_HEIGHT = 800;
    public static final int MIN_WIDTH = 320;
    public static final int MAX_WIDTH = 2_560;
    public static final int MIN_HEIGHT = 240;
    public static final int MAX_HEIGHT = 1_600;
    public static final int DEFAULT_FPS = 60;
    public static final int DEFAULT_BITRATE_KBPS = 2_500;
    public static final int MIN_BITRATE_KBPS = 500;
    public static final int MAX_BITRATE_KBPS = 12_000;

    public static final int MSG_HELLO = 0x01;
    public static final int MSG_CHALLENGE = 0x02;
    public static final int MSG_AUTH_PROOF = 0x03;
    public static final int MSG_AUTH_OK = 0x04;
    public static final int MSG_AUTH_FAIL = 0x05;
    public static final int MSG_VIDEO_CONFIG = 0x06;
    public static final int MSG_REQUEST_IDR = 0x07;
    public static final int MSG_UPDATE_PARAMS = 0x08;
    public static final int MSG_PING = 0x09;
    public static final int MSG_PONG = 0x0A;
    public static final int MSG_TCP_VIDEO_FRAME = 0x0B;
    public static final int MSG_DISCONNECT = 0x0C;
    /** Touch input, tablet → host; only after AUTH_OK reported touch as usable. */
    public static final int MSG_INPUT_POINTER = 0x0D;
    public static final int MSG_INPUT_SCROLL = 0x0E;
    /** Host → tablet: the touch input state changed. */
    public static final int MSG_INPUT_STATUS = 0x0F;
    /** Three-finger swipe gesture, tablet → host (Mission Control / App Exposé / Spaces). */
    public static final int MSG_INPUT_SWIPE = 0x10;
    /** Relative cursor motion (trackpad mode), tablet → host. */
    public static final int MSG_INPUT_MOVE_REL = 0x11;
    /** Staged UTF-8 text typed on the tablet's virtual keyboard bar, tablet → host. */
    public static final int MSG_INPUT_TEXT = 0x12;
    /** Special key press (Return / Backspace / Tab / Escape), tablet → host. */
    public static final int MSG_INPUT_KEY = 0x13;
    /** Host → tablet: a text input gained focus after a tablet click, open virtual keyboard bar. */
    public static final int MSG_SHOW_KEYBOARD = 0x14;
    /** Audio streaming toggle, tablet → host (1 byte: 0 = off, 1 = on). */
    public static final int MSG_SET_AUDIO = 0x15;
    /** Self-contained IMA-ADPCM audio frame for TCP fallback, host → tablet. */
    public static final int MSG_TCP_AUDIO_FRAME = 0x16;
    /** Host → tablet: audio streaming state changed (1 byte: AudioState). */
    public static final int MSG_AUDIO_STATUS = 0x17;
    /** Lock / unlock the Mac's own keyboard and trackpad, tablet → host (1 byte). Only after INPUT_LOCK_STATUS. */
    public static final int MSG_SET_INPUT_LOCK = 0x18;
    /** Host → tablet: local input lock state changed ([state:1][reason:1]). */
    public static final int MSG_INPUT_LOCK_STATUS = 0x19;
    /** Three-finger swipe that follows the fingers, tablet → host. Only after INPUT_FEATURES said so. */
    public static final int MSG_INPUT_SWIPE_TRACK = 0x1A;
    /** Host → tablet: what the host understands beyond v1 touch input ([features:1]). */
    public static final int MSG_INPUT_FEATURES = 0x1B;
    /** A physical keyboard key as a macOS key code, tablet → host; only after FEATURE_HARDWARE_KEYBOARD. */
    public static final int MSG_INPUT_HARDWARE_KEY = 0x1C;
    /** Raw relative motion, buttons and wheel of a physical mouse, tablet → host; only after FEATURE_MOUSE_REL. */
    public static final int MSG_INPUT_MOUSE_REL = 0x1D;
    /** Host → tablet: start (1) or stop (0) sending the microphone. Only to tablets with CAP_MIC. */
    public static final int MSG_MIC_REQUEST = 0x1E;
    /** Tablet → host: one MicEncoder frame. Only after MIC_REQUEST, so older hosts never see it. */
    public static final int MSG_MIC_FRAME = 0x1F;
    /** Tablet → host: one MIC_* state byte. Only after MIC_REQUEST. */
    public static final int MSG_MIC_STATUS = 0x20;
    /** Tablet → host: a TCP video frame reached the decoder. Only after FEATURE_VIDEO_ACK. */
    public static final int MSG_VIDEO_ACK = 0x21;
    /** Host → tablet: start or stop the camera (decodeCameraRequest). Only to tablets with CAPX_CAMERA. */
    public static final int MSG_CAMERA_REQUEST = 0x22;
    /** Tablet → host: [flags:1][ptsUs:u64][Annex-B access unit]. Only after CAMERA_REQUEST. */
    public static final int MSG_CAMERA_FRAME = 0x23;
    /** Tablet → host: encodeCameraStatus. Only after CAMERA_REQUEST. */
    public static final int MSG_CAMERA_STATUS = 0x24;
    // Remote files and terminal (RemoteProtocol.java), only with CAPX_REMOTE_ACCESS.
    public static final int MSG_REMOTE_STATUS = 0x25;
    public static final int MSG_FILE_REQUEST = 0x26;
    public static final int MSG_FILE_RESPONSE = 0x27;
    public static final int MSG_FILE_CHUNK = 0x28;
    public static final int MSG_FILE_ACK = 0x29;
    public static final int MSG_TERMINAL_DATA = 0x2A;
    public static final int MSG_TERMINAL_CONTROL = 0x2B;
    public static final int MSG_SET_VIDEO_PAUSED = 0x2C;
    /** Host → tablet: whether the Mac takes the tablet's clipboard (decodeClipboardStatus). Only with CAPX_CLIPBOARD. */
    public static final int MSG_CLIPBOARD_STATUS = 0x2D;
    /** Tablet → host: [kind:1][content], what the tablet copied. Only after CLIPBOARD_STATUS said the Mac takes it. */
    public static final int MSG_CLIPBOARD_DATA = 0x2E;
    /** Host → tablet: live reachable routes (USB/LAN/VPN/WSS). Only with CAPX_HOST_ROUTES. */
    public static final int MSG_HOST_ROUTES = 0x2F;
    /** The highest message type this build knows; the frame reader rejects anything above it. */
    public static final int MSG_LAST = MSG_HOST_ROUTES;

    /** HELLO's optional trailing byte. Older hosts ignore it. */
    public static final int CAP_TOUCH_INPUT = 1;
    public static final int CAP_AUDIO = 1 << 1;
    // 1 << 2 is remembered pairing (DevicePairing.CAP_PAIRING).
    public static final int CAP_INPUT_LOCK = 1 << 3;
    public static final int CAP_SWIPE_TRACKING = 1 << 4;
    public static final int CAP_HARDWARE_KEYBOARD = 1 << 5;
    public static final int CAP_MOUSE_REL = 1 << 6;
    public static final int CAP_MIC = 1 << 7;

    /** HELLO's second capability byte, written after the pairing identity. Older hosts ignore it. */
    public static final int CAPX_CAMERA = 1;
    /** The tablet has the File & Terminal page (MSG_FILE_REQUEST, MSG_TERMINAL_CONTROL, …). */
    public static final int CAPX_REMOTE_ACCESS = 1 << 1;
    /** The tablet sends what it copies to the Mac's clipboard (MSG_CLIPBOARD_STATUS / MSG_CLIPBOARD_DATA). */
    public static final int CAPX_CLIPBOARD = 1 << 2;
    /** The tablet accepts live multi-route updates (MSG_HOST_ROUTES). */
    public static final int CAPX_HOST_ROUTES = 1 << 3;

    public static final int ROUTE_LAN = 0;
    public static final int ROUTE_REMOTE = 1;
    public static final int ROUTE_WSS = 2;
    public static final int ROUTE_USB = 3;
    public static final int MAX_HOST_ROUTES = 16;
    public static final int MAX_HOST_ROUTE_BYTES = 512;

    /** One live route advertised by the host in MSG_HOST_ROUTES. */
    public static final class HostRoute {
        public final int kind;
        public final String host;
        public final int port;

        public HostRoute(int kind, String host, int port) {
            this.kind = kind;
            this.host = host;
            this.port = port;
        }
    }

    /** MSG_CLIPBOARD_STATUS flag: the Mac puts what the tablet sends on its clipboard. */
    public static final int CLIPBOARD_FROM_TABLET = 1;
    /** MSG_CLIPBOARD_DATA kind: UTF-8 text. */
    public static final int CLIPBOARD_KIND_TEXT = 1;
    /** Most text bytes one MSG_CLIPBOARD_DATA carries (the payload stays one control message). */
    public static final int MAX_CLIPBOARD_TEXT_BYTES = MAX_TCP_PAYLOAD - 1;

    /** MSG_CAMERA_STATUS states. */
    public static final int CAMERA_OFF = 0;
    public static final int CAMERA_ACTIVE = 1;
    public static final int CAMERA_DENIED = 2;
    public static final int CAMERA_UNAVAILABLE = 3;
    public static final int CAMERA_FACING_FRONT = 0;
    public static final int CAMERA_FACING_BACK = 1;
    public static final int CAMERA_FLAG_KEYFRAME = 1;
    public static final int CAMERA_FRAME_HEADER = 9;
    /** Matches the host's CameraFramePayload.maxSize. */
    public static final int MAX_CAMERA_FRAME_PAYLOAD = 1 << 20;

    /** MSG_MIC_STATUS states. */
    public static final int MIC_OFF = 0;
    public static final int MIC_ACTIVE = 1;
    public static final int MIC_DENIED = 2;
    public static final int MIC_UNAVAILABLE = 3;

    /** INPUT_FEATURES bits. */
    public static final int FEATURE_SWIPE_TRACKING = 1;
    public static final int FEATURE_HARDWARE_KEYBOARD = 1 << 1;
    public static final int FEATURE_MOUSE_REL = 1 << 2;
    /** The host paces TCP video by MSG_VIDEO_ACK: acknowledge every TCP video frame. */
    public static final int FEATURE_VIDEO_ACK = 1 << 3;
    /** The host runs on Windows: adapt keyboard shortcut labels and Ctrl-based buttons only for Windows. */
    public static final int FEATURE_WINDOWS_HOST = 1 << 4;

    /** INPUT_MOUSE_REL button bits. */
    public static final int MOUSE_LEFT = 1;
    public static final int MOUSE_RIGHT = 1 << 1;
    public static final int MOUSE_MIDDLE = 1 << 2;
    public static final int MOUSE_BACK = 1 << 3;
    public static final int MOUSE_FORWARD = 1 << 4;

    /** INPUT_HARDWARE_KEY flags. */
    public static final int HW_KEY_DOWN = 1;
    public static final int HW_KEY_REPEAT = 1 << 1;
    public static final int MAX_MAC_KEY_CODE = 127;

    /** INPUT_LOCK_STATUS state. Hosts that predate the lock never send it: unavailable. */
    public static final int LOCK_UNAVAILABLE = 0;
    public static final int LOCK_UNLOCKED = 1;
    public static final int LOCK_LOCKED = 2;
    /** Locked, but macOS Secure Input lets the Mac's keyboard through; trackpad stays locked. */
    public static final int LOCK_LOCKED_KEYBOARD_OPEN = 3;

    /** INPUT_LOCK_STATUS reason: why the state changed. */
    public static final int LOCK_REASON_NONE = 0;
    public static final int LOCK_REASON_TABLET = 1;
    public static final int LOCK_REASON_MAC_SHORTCUT = 2;
    public static final int LOCK_REASON_MAC_CLICKS = 3;
    public static final int LOCK_REASON_MENU_BAR = 4;
    public static final int LOCK_REASON_TAP_FAILED = 5;
    public static final int LOCK_REASON_INPUT_UNAVAILABLE = 6;
    public static final int LOCK_REASON_TIME_LIMIT = 7;

    /** AUTH_OK's optional trailing byte and INPUT_STATUS. Older hosts send none: unavailable. */
    public static final int INPUT_UNAVAILABLE = 0;
    public static final int INPUT_NEEDS_PERMISSION = 1;
    public static final int INPUT_ACTIVE = 2;
    public static final int INPUT_DRY_RUN = 3;

    /** AUTH_OK's optional byte 15 and AUDIO_STATUS. Older hosts send none: unavailable. */
    public static final int AUDIO_UNAVAILABLE = 0;
    public static final int AUDIO_OFF = 1;
    public static final int AUDIO_ACTIVE = 2;

    public static final int POINTER_MOVE = 0;
    public static final int POINTER_DOWN = 1;
    public static final int POINTER_UP = 2;
    /** Press / release at the Mac's current cursor position (trackpad mode). */
    public static final int POINTER_DOWN_HERE = 3;
    public static final int POINTER_UP_HERE = 4;
    /** Starts a trackpad tap-and-drag at the current cursor with clickState 1 (no double-click side effects). */
    public static final int POINTER_DOWN_DRAG_HERE = 5;
    public static final int BUTTON_LEFT = 0;
    public static final int BUTTON_RIGHT = 1;

    public static final int SCROLL_BEGAN = 1;
    public static final int SCROLL_CHANGED = 2;
    public static final int SCROLL_ENDED = 3;
    public static final int SCROLL_MOMENTUM_BEGAN = 4;
    public static final int SCROLL_MOMENTUM = 5;
    public static final int SCROLL_MOMENTUM_ENDED = 6;
    /** Same as SCROLL_BEGAN, but scrolls at the Mac's current cursor position (trackpad mode). */
    public static final int SCROLL_BEGAN_AT_CURSOR = 7;

    public static final int SWIPE_UP = 1;
    public static final int SWIPE_DOWN = 2;
    public static final int SWIPE_LEFT = 3;
    public static final int SWIPE_RIGHT = 4;

    /** INPUT_SWIPE_TRACK phase; on ENDED the host decides from travel and speed whether it completes. */
    public static final int SWIPE_TRACK_BEGAN = 1;
    public static final int SWIPE_TRACK_CHANGED = 2;
    public static final int SWIPE_TRACK_ENDED = 3;
    public static final int SWIPE_TRACK_CANCELLED = 4;
    /** INPUT_SWIPE_TRACK axis, fixed when the swipe begins. */
    public static final int SWIPE_AXIS_HORIZONTAL = 1;
    public static final int SWIPE_AXIS_VERTICAL = 2;

    /** Positions and distances on the wire are fractions of the video frame, 0..65535. */
    public static final int INPUT_FULL_SCALE = 65_535;

    public static final int MAX_INPUT_TEXT_BYTES = 4_096;
    public static final int TEXT_FLAG_SUBMIT_ENTER = 1;
    public static final int KEY_RETURN = 1;
    public static final int KEY_BACKSPACE = 2;
    public static final int KEY_TAB = 3;
    public static final int KEY_ESCAPE = 4;

    public static final int TRANSPORT_UDP = 0;
    public static final int TRANSPORT_TCP = 1;

    public static final int AUTH_FAIL_BAD_PIN = 1;
    public static final int AUTH_FAIL_BAD_VERSION = 2;
    public static final int AUTH_FAIL_BUSY = 3;
    public static final int AUTH_FAIL_RATE_LIMITED = 4;

    public static final int FLAG_KEYFRAME = 1;
    public static final int FLAG_END_OF_FRAME = 1 << 1;

    public static final int NAL_IDR = 5;
    public static final int NAL_SPS = 7;
    public static final int NAL_PPS = 8;

    private Protocol() {}

    /** A malformed or hostile message. {@link #kind} says what was wrong. */
    public static final class WireFormatException extends IOException {
        private static final long serialVersionUID = 1L;
        public static final int INVALID_MAGIC = 1;
        public static final int UNSUPPORTED_VERSION = 2;
        public static final int UNKNOWN_TYPE = 3;
        public static final int TOO_LARGE = 4;
        public static final int TRUNCATED = 5;
        public static final int INVALID_VALUE = 6;

        public final int kind;

        public WireFormatException(int kind, String message) {
            super(message);
            this.kind = kind;
        }
    }

    // ---- Big-endian helpers ----

    public static void putU16(byte[] b, int offset, int value) {
        b[offset] = (byte) (value >>> 8);
        b[offset + 1] = (byte) value;
    }

    public static void putU32(byte[] b, int offset, long value) {
        for (int i = 0; i < 4; i++) b[offset + i] = (byte) (value >>> (24 - 8 * i));
    }

    public static void putU64(byte[] b, int offset, long value) {
        for (int i = 0; i < 8; i++) b[offset + i] = (byte) (value >>> (56 - 8 * i));
    }

    public static int u16(byte[] b, int offset) {
        return ((b[offset] & 0xFF) << 8) | (b[offset + 1] & 0xFF);
    }

    public static long u32(byte[] b, int offset) {
        return ((long) (b[offset] & 0xFF) << 24) | ((b[offset + 1] & 0xFF) << 16) | ((b[offset + 2] & 0xFF) << 8)
                | (b[offset + 3] & 0xFF);
    }

    public static long u64(byte[] b, int offset) {
        long value = 0;
        for (int i = 0; i < 8; i++) value = (value << 8) | (b[offset + i] & 0xFF);
        return value;
    }

    // ---- TCP control framing: [magic "TM":2][version:1][type:1][length:u32][payload] ----

    public static int maxPayload(int type) {
        if (type == MSG_TCP_VIDEO_FRAME) return MAX_TCP_VIDEO_PAYLOAD;
        return type == MSG_CAMERA_FRAME ? MAX_CAMERA_FRAME_PAYLOAD : MAX_TCP_PAYLOAD;
    }

    public static byte[] encodeControlFrame(int type, byte[] payload) {
        int length = payload == null ? 0 : payload.length;
        byte[] frame = new byte[TCP_HEADER_SIZE + length];
        frame[0] = TCP_MAGIC_0;
        frame[1] = TCP_MAGIC_1;
        frame[2] = (byte) VERSION;
        frame[3] = (byte) type;
        putU32(frame, 4, length);
        if (length > 0) System.arraycopy(payload, 0, frame, TCP_HEADER_SIZE, length);
        return frame;
    }

    /**
     * Reads whole control frames from a socket stream into one reusable buffer. A
     * {@link java.net.SocketTimeoutException} thrown by the stream leaves any partial frame in
     * place, so a short socket timeout can double as a tick without losing data.
     */
    public static final class ControlFrameReader {
        private final InputStream in;
        private final byte[] header = new byte[TCP_HEADER_SIZE];
        private int headerFilled;
        private int pendingType = -1;
        private int pendingLength = -1;
        private byte[] payload = new byte[256];
        private int payloadFilled;
        private int lastLength;

        public ControlFrameReader(InputStream in) {
            this.in = in;
        }

        /**
         * Blocks until one whole frame is read and returns its type; {@link #payload()} and
         * {@link #payloadLength()} then describe it until the next call. A hostile header is
         * rejected before anything is buffered for it.
         */
        public int read() throws IOException {
            while (headerFilled < TCP_HEADER_SIZE) {
                int n = in.read(header, headerFilled, TCP_HEADER_SIZE - headerFilled);
                if (n < 0) throw new EOFException("connection closed");
                for (int i = headerFilled; i < Math.min(2, headerFilled + n); i++) {
                    if (header[i] != (i == 0 ? TCP_MAGIC_0 : TCP_MAGIC_1)) {
                        throw new WireFormatException(WireFormatException.INVALID_MAGIC, "bad magic");
                    }
                }
                headerFilled += n;
            }
            if (pendingLength < 0) {
                int version = header[2] & 0xFF;
                if (version != VERSION) {
                    throw new WireFormatException(WireFormatException.UNSUPPORTED_VERSION, "protocol v" + version);
                }
                int type = header[3] & 0xFF;
                if (type < MSG_HELLO || type > MSG_LAST) {
                    throw new WireFormatException(WireFormatException.UNKNOWN_TYPE, "type " + type);
                }
                long length = u32(header, 4);
                if (length > maxPayload(type)) {
                    throw new WireFormatException(WireFormatException.TOO_LARGE, "length " + length);
                }
                if (payload.length < length) {
                    payload = new byte[(int) Math.max(length, Math.min(payload.length * 2L, maxPayload(type)))];
                }
                pendingType = type;
                pendingLength = (int) length;
                payloadFilled = 0;
            }
            while (payloadFilled < pendingLength) {
                int n = in.read(payload, payloadFilled, pendingLength - payloadFilled);
                if (n < 0) throw new EOFException("connection closed mid-frame");
                payloadFilled += n;
            }
            int type = pendingType;
            lastLength = pendingLength;
            headerFilled = 0;
            pendingType = -1;
            pendingLength = -1;
            return type;
        }

        /** The internal buffer: valid for {@link #payloadLength()} bytes until the next read. */
        public byte[] payload() {
            return payload;
        }

        public int payloadLength() {
            return lastLength;
        }

        public byte[] copyPayload() {
            return Arrays.copyOf(payload, lastLength);
        }
    }

    // ---- Control payloads ----

    /** capabilities: {@link #CAP_TOUCH_INPUT} or 0, sent as an 11th byte older hosts ignore. */
    public static byte[] encodeHello(int udpPort, int width, int height, int fps, int bitrateKbps, int transport,
            int capabilities) {
        byte[] p = new byte[11];
        putU16(p, 0, udpPort);
        putU16(p, 2, width);
        putU16(p, 4, height);
        p[6] = (byte) fps;
        putU16(p, 7, bitrateKbps);
        p[9] = (byte) transport;
        p[10] = (byte) capabilities;
        return p;
    }

    /** What the host granted. */
    public static final class AuthOk {
        public final long sessionId;
        public final int width;
        public final int height;
        public final int fps;
        public final int transport;
        /** One of the INPUT_* states; INPUT_UNAVAILABLE from hosts that predate touch input. */
        public final int inputState;
        /** One of the AUDIO_* states; AUDIO_UNAVAILABLE from hosts that predate audio streaming. */
        public final int audioState;

        public AuthOk(long sessionId, int width, int height, int fps, int transport, int inputState, int audioState) {
            this.sessionId = sessionId;
            this.width = width;
            this.height = height;
            this.fps = fps;
            this.transport = transport;
            this.inputState = inputState;
            this.audioState = audioState;
        }
    }

    public static AuthOk decodeAuthOk(byte[] p, int length) throws WireFormatException {
        require(length >= 14, "AUTH_OK");
        int transport = p[13] & 0xFF;
        if (transport != TRANSPORT_UDP && transport != TRANSPORT_TCP) {
            throw new WireFormatException(WireFormatException.INVALID_VALUE, "transport " + transport);
        }
        int inputState = length >= 15 ? knownInputState(p[14] & 0xFF) : INPUT_UNAVAILABLE;
        int audioState = length >= 16 ? knownAudioState(p[15] & 0xFF) : AUDIO_UNAVAILABLE;
        return new AuthOk(u64(p, 0), u16(p, 8), u16(p, 10), p[12] & 0xFF, transport, inputState, audioState);
    }

    public static int decodeInputStatus(byte[] p, int length) throws WireFormatException {
        require(length >= 1, "INPUT_STATUS");
        return knownInputState(p[0] & 0xFF);
    }

    public static byte[] encodeSetAudio(boolean enabled) {
        return new byte[] {(byte) (enabled ? 1 : 0)};
    }

    public static int decodeAudioStatus(byte[] p, int length) throws WireFormatException {
        require(length >= 1, "AUDIO_STATUS");
        return knownAudioState(p[0] & 0xFF);
    }

    /** What the host asks of the camera (MSG_CAMERA_REQUEST, 7 bytes). */
    public static final class CameraRequest {
        public final boolean enabled;
        public final int facing;
        /** The shorter side to aim for (720 → 1280×720). */
        public final int shortSide;
        public final int fps;
        public final int bitrateKbps;

        public CameraRequest(boolean enabled, int facing, int shortSide, int fps, int bitrateKbps) {
            this.enabled = enabled;
            this.facing = facing;
            this.shortSide = shortSide;
            this.fps = fps;
            this.bitrateKbps = bitrateKbps;
        }
    }

    public static CameraRequest decodeCameraRequest(byte[] p, int length) throws WireFormatException {
        require(length >= 7, "CAMERA_REQUEST");
        int raw = p[0] & 0xFF;
        if (raw > 1) throw new WireFormatException(WireFormatException.INVALID_VALUE, "cameraRequest " + raw);
        int facing = (p[1] & 0xFF) == CAMERA_FACING_BACK ? CAMERA_FACING_BACK : CAMERA_FACING_FRONT;
        return new CameraRequest(raw == 1, facing, u16(p, 2), p[4] & 0xFF, u16(p, 5));
    }

    /** rotationDegrees: clockwise turn that shows the encoded picture upright. */
    public static byte[] encodeCameraStatus(int state, int facing, int width, int height, int rotationDegrees) {
        byte[] p = new byte[7];
        p[0] = (byte) state;
        p[1] = (byte) facing;
        putU16(p, 2, width);
        putU16(p, 4, height);
        p[6] = (byte) ((((rotationDegrees % 360) + 360) % 360) / 90);
        return p;
    }

    /** MSG_CLIPBOARD_STATUS: whether the Mac takes the tablet's clipboard now (unknown bits are a later host's). */
    public static boolean decodeClipboardStatus(byte[] p, int length) throws WireFormatException {
        require(length >= 1, "CLIPBOARD_STATUS");
        return (p[0] & CLIPBOARD_FROM_TABLET) != 0;
    }

    /** MSG_CLIPBOARD_DATA with text, or null when the text is over MAX_CLIPBOARD_TEXT_BYTES as UTF-8. */
    public static byte[] encodeClipboardText(String text) {
        byte[] utf8 = text.getBytes(StandardCharsets.UTF_8);
        if (utf8.length > MAX_CLIPBOARD_TEXT_BYTES) return null;
        byte[] p = new byte[1 + utf8.length];
        p[0] = (byte) CLIPBOARD_KIND_TEXT;
        System.arraycopy(utf8, 0, p, 1, utf8.length);
        return p;
    }

    public static byte[] encodeCameraFrame(int flags, long ptsUs, byte[] data, int offset, int length) {
        byte[] p = new byte[CAMERA_FRAME_HEADER + length];
        p[0] = (byte) flags;
        putU64(p, 1, ptsUs);
        System.arraycopy(data, offset, p, CAMERA_FRAME_HEADER, length);
        return p;
    }

    public static boolean decodeMicRequest(byte[] p, int length) throws WireFormatException {
        require(length >= 1, "MIC_REQUEST");
        int raw = p[0] & 0xFF;
        if (raw > 1) throw new WireFormatException(WireFormatException.INVALID_VALUE, "micRequest " + raw);
        return raw == 1;
    }

    public static byte[] encodeMicStatus(int state) {
        return new byte[] {(byte) state};
    }

    public static byte[] encodeSetInputLock(boolean locked) {
        return new byte[] {(byte) (locked ? 1 : 0)};
    }

    /** INPUT_LOCK_STATUS: [state, reason]. A missing reason byte reads as none, unknown values as unavailable / none. */
    public static int[] decodeInputLockStatus(byte[] p, int length) throws WireFormatException {
        require(length >= 1, "INPUT_LOCK_STATUS");
        int state = p[0] & 0xFF;
        int reason = length >= 2 ? p[1] & 0xFF : LOCK_REASON_NONE;
        return new int[] {
            state <= LOCK_LOCKED_KEYBOARD_OPEN ? state : LOCK_UNAVAILABLE,
            reason <= LOCK_REASON_TIME_LIMIT ? reason : LOCK_REASON_NONE,
        };
    }

    /** INPUT_FEATURES: the FEATURE_* bits; unknown ones are kept, never an error. */
    public static int decodeInputFeatures(byte[] p, int length) throws WireFormatException {
        require(length >= 1, "INPUT_FEATURES");
        return p[0] & 0xFF;
    }

    public static boolean isLocked(int lockState) {
        return lockState == LOCK_LOCKED || lockState == LOCK_LOCKED_KEYBOARD_OPEN;
    }

    /** Unknown future states read as unavailable rather than failing the session. */
    private static int knownInputState(int state) {
        return state <= INPUT_DRY_RUN ? state : INPUT_UNAVAILABLE;
    }

    private static int knownAudioState(int state) {
        return state <= AUDIO_ACTIVE ? state : AUDIO_UNAVAILABLE;
    }

    public static boolean isUdpAudioPacket(byte[] d, int length) {
        return d != null && length >= UDP_AUDIO_HEADER_SIZE && length <= MAX_UDP_DATAGRAM && length <= d.length
                && d[0] == UDP_AUDIO_MAGIC_0 && d[1] == UDP_AUDIO_MAGIC_1;
    }

    /** Returns the sessionId inside a valid UDP audio datagram, or 0 if malformed. */
    public static long parseUdpAudioSessionId(byte[] d, int length) {
        if (!isUdpAudioPacket(d, length) || (d[2] & 0xFF) != VERSION) return 0;
        return u64(d, 4);
    }

    /** action: POINTER_*; button: BUTTON_*; x, y: 0..65535 across the video frame. */
    public static byte[] encodeInputPointer(int action, int button, int x, int y) {
        byte[] p = new byte[6];
        p[0] = (byte) action;
        p[1] = (byte) button;
        putU16(p, 2, x);
        putU16(p, 4, y);
        return p;
    }

    /**
     * phase: SCROLL_*; dx, dy: finger movement in 1/65535 of the video width / height (positive =
     * right / down, int16); x, y: where the fingers are.
     */
    public static byte[] encodeInputScroll(int phase, int dx, int dy, int x, int y) {
        byte[] p = new byte[9];
        p[0] = (byte) phase;
        putU16(p, 1, dx & 0xFFFF);
        putU16(p, 3, dy & 0xFFFF);
        putU16(p, 5, x);
        putU16(p, 7, y);
        return p;
    }

    /**
     * phase: SWIPE_TRACK_*; axis: SWIPE_AXIS_*; travel: finger movement along the axis since the
     * swipe began, in 1/65535 of the video width / height (positive = right / down); velocity: speed
     * along the axis at release, same units per second (0 before ENDED); x, y: where the fingers are.
     */
    public static byte[] encodeInputSwipeTrack(int phase, int axis, int travel, int velocity, int x, int y) {
        byte[] p = new byte[14];
        p[0] = (byte) phase;
        p[1] = (byte) axis;
        putU32(p, 2, travel);
        putU32(p, 6, velocity);
        putU16(p, 10, x);
        putU16(p, 12, y);
        return p;
    }

    /** fingers: 3; direction: SWIPE_*; x, y: gesture location in 0..65535 across the video frame. */
    public static byte[] encodeInputSwipe(int fingers, int direction, int x, int y) {
        byte[] p = new byte[6];
        p[0] = (byte) fingers;
        p[1] = (byte) direction;
        putU16(p, 2, x);
        putU16(p, 4, y);
        return p;
    }

    /** dx, dy: relative finger movement in 1/65535 of the video width / height (signed int16). */
    public static byte[] encodeInputMoveRel(int dx, int dy) {
        byte[] p = new byte[4];
        putU16(p, 0, dx & 0xFFFF);
        putU16(p, 2, dy & 0xFFFF);
        return p;
    }

    /** Encodes UTF-8 text capped safely at {@link #MAX_INPUT_TEXT_BYTES} without splitting multi-byte chars. */
    public static byte[] encodeInputText(String text, boolean submitEnter) {
        byte[] utf8 = (text == null ? "" : text).getBytes(StandardCharsets.UTF_8);
        int len = Math.min(utf8.length, MAX_INPUT_TEXT_BYTES);
        // Back up off any UTF-8 continuation byte (10xxxxxx) if truncated mid-character.
        if (len < utf8.length) {
            while (len > 0 && (utf8[len] & 0xC0) == 0x80) len--;
        }
        byte[] p = new byte[3 + len];
        p[0] = (byte) (submitEnter ? TEXT_FLAG_SUBMIT_ENTER : 0);
        putU16(p, 1, len);
        System.arraycopy(utf8, 0, p, 3, len);
        return p;
    }

    /** INPUT_HARDWARE_KEY: [flags][macKeyCode:u16][modifiers] (HardwareKeys.MOD_* bits). */
    public static byte[] encodeInputHardwareKey(boolean down, boolean repeat, int macKeyCode, int modifiers) {
        if (macKeyCode < 0 || macKeyCode > MAX_MAC_KEY_CODE) throw new IllegalArgumentException("mac key " + macKeyCode);
        byte[] p = new byte[4];
        p[0] = (byte) ((down ? HW_KEY_DOWN : 0) | (repeat ? HW_KEY_REPEAT : 0));
        putU16(p, 1, macKeyCode);
        p[3] = (byte) modifiers;
        return p;
    }

    /**
     * INPUT_MOUSE_REL: [dx:i16][dy:i16][buttons][wheelV:i8][wheelH:i8]. dx, dy in raw mouse counts,
     * buttons the full held state (MOUSE_*), wheelV notches away from the user positive.
     */
    public static byte[] encodeInputMouseRel(int dx, int dy, int buttons, int wheelV, int wheelH) {
        byte[] p = new byte[7];
        putU16(p, 0, clamp(dx, Short.MIN_VALUE, Short.MAX_VALUE) & 0xFFFF);
        putU16(p, 2, clamp(dy, Short.MIN_VALUE, Short.MAX_VALUE) & 0xFFFF);
        p[4] = (byte) buttons;
        p[5] = (byte) clamp(wheelV, Byte.MIN_VALUE, Byte.MAX_VALUE);
        p[6] = (byte) clamp(wheelH, Byte.MIN_VALUE, Byte.MAX_VALUE);
        return p;
    }

    private static int clamp(int v, int min, int max) {
        return Math.max(min, Math.min(max, v));
    }

    public static byte[] encodeInputKey(int keyCode) {
        return new byte[] {(byte) keyCode};
    }

    /** A view coordinate as a wire position: 0..65535 across {@code size}, clamped. */
    public static int toInputPosition(float position, float size) {
        if (size <= 0) return 0;
        float fraction = position / size;
        if (fraction <= 0) return 0;
        if (fraction >= 1) return INPUT_FULL_SCALE;
        return Math.round(fraction * INPUT_FULL_SCALE);
    }

    public static int decodeAuthFail(byte[] p, int length) throws WireFormatException {
        require(length >= 1, "AUTH_FAIL");
        return p[0] & 0xFF;
    }

    public static String authFailName(int reason) {
        switch (reason) {
            case AUTH_FAIL_BAD_PIN: return "BAD_PIN";
            case AUTH_FAIL_BAD_VERSION: return "BAD_VERSION";
            case AUTH_FAIL_BUSY: return "BUSY";
            case AUTH_FAIL_RATE_LIMITED: return "RATE_LIMITED";
            default: return "UNKNOWN(" + reason + ")";
        }
    }

    /** SPS / PPS as raw NAL units (no start code). */
    public static final class VideoConfig {
        public final byte[] sps;
        public final byte[] pps;

        public VideoConfig(byte[] sps, byte[] pps) {
            this.sps = sps;
            this.pps = pps;
        }
    }

    public static VideoConfig decodeVideoConfig(byte[] p, int length) throws WireFormatException {
        require(length >= 2, "VIDEO_CONFIG");
        int spsLength = u16(p, 0);
        require(length >= 2 + spsLength + 2, "VIDEO_CONFIG sps");
        int ppsLength = u16(p, 2 + spsLength);
        require(length >= 4 + spsLength + ppsLength, "VIDEO_CONFIG pps");
        if (spsLength == 0 || ppsLength == 0) {
            throw new WireFormatException(WireFormatException.INVALID_VALUE, "empty parameter set");
        }
        return new VideoConfig(Arrays.copyOfRange(p, 2, 2 + spsLength),
                Arrays.copyOfRange(p, 4 + spsLength, 4 + spsLength + ppsLength));
    }

    public static byte[] encodeRequestIdr(long lastGoodSeq) {
        byte[] p = new byte[4];
        putU32(p, 0, lastGoodSeq);
        return p;
    }

    public static byte[] encodeVideoAck(long frameSeq) {
        byte[] p = new byte[4];
        putU32(p, 0, frameSeq);
        return p;
    }

    public static byte[] encodeUpdateParams(int fps, int bitrateKbps) {
        byte[] p = new byte[3];
        p[0] = (byte) fps;
        putU16(p, 1, bitrateKbps);
        return p;
    }

    public static byte[] encodePing(long timestampMs) {
        byte[] p = new byte[8];
        putU64(p, 0, timestampMs);
        return p;
    }

    public static long decodePing(byte[] p, int length) throws WireFormatException {
        require(length >= 8, "PING/PONG");
        return u64(p, 0);
    }

    private static void require(boolean condition, String what) throws WireFormatException {
        if (!condition) throw new WireFormatException(WireFormatException.TRUNCATED, what + " truncated");
    }

    // ---- Video headers ----

    /** Reusable (allocation-free) view of a UDP datagram header or a TCP_VIDEO_FRAME prefix. */
    public static final class VideoHeader {
        public int flags;
        public long sessionId;
        public long frameSeq;
        public int fragIdx;
        public int fragCount;
        public long ptsUs;

        public boolean isKeyframe() {
            return (flags & FLAG_KEYFRAME) != 0;
        }

        /**
         * 28-byte header: magic "TV", version, flags, sessionId, frameSeq, fragIdx, fragCount,
         * ptsUs. Returns false (and leaves the fields alone) for anything malformed.
         */
        public boolean parseUdp(byte[] d, int length) {
            if (d == null || length < UDP_HEADER_SIZE || length > MAX_UDP_DATAGRAM || length > d.length) return false;
            if (d[0] != UDP_MAGIC_0 || d[1] != UDP_MAGIC_1 || (d[2] & 0xFF) != VERSION) return false;
            int idx = u16(d, 16);
            int count = u16(d, 18);
            if (count == 0 || count > MAX_FRAGMENTS || idx >= count) return false;
            flags = d[3] & 0xFF;
            sessionId = u64(d, 4);
            frameSeq = u32(d, 12);
            fragIdx = idx;
            fragCount = count;
            ptsUs = u64(d, 20);
            return true;
        }

        /** TCP_VIDEO_FRAME prefix: frameSeq:u32, flags:u8, ptsUs:u64; the Annex-B frame follows. */
        public boolean parseTcpVideo(byte[] p, int length) {
            if (p == null || length < TCP_VIDEO_HEADER_SIZE || length > p.length) return false;
            frameSeq = u32(p, 0);
            flags = p[4] & 0xFF;
            ptsUs = u64(p, 5);
            sessionId = 0;
            fragIdx = 0;
            fragCount = 1;
            return true;
        }
    }

    public static boolean decodeUdpHeader(byte[] datagram, int length, VideoHeader out) {
        return out.parseUdp(datagram, length);
    }

    /**
     * Same split as the host's PacketFragmenter: every fragment except the last carries exactly
     * {@link #MAX_UDP_PAYLOAD} bytes; KEYFRAME is on every fragment, END_OF_FRAME on the last.
     */
    public static byte[][] fragment(byte[] frame, int length, long sessionId, long frameSeq, long ptsUs, boolean keyframe) {
        if (length <= 0 || length > MAX_FRAME_BYTES || length > frame.length) return new byte[0][];
        int count = (length + MAX_UDP_PAYLOAD - 1) / MAX_UDP_PAYLOAD;
        byte[][] datagrams = new byte[count][];
        for (int i = 0; i < count; i++) {
            int offset = i * MAX_UDP_PAYLOAD;
            int chunk = Math.min(MAX_UDP_PAYLOAD, length - offset);
            byte[] d = new byte[UDP_HEADER_SIZE + chunk];
            d[0] = UDP_MAGIC_0;
            d[1] = UDP_MAGIC_1;
            d[2] = (byte) VERSION;
            d[3] = (byte) ((keyframe ? FLAG_KEYFRAME : 0) | (i == count - 1 ? FLAG_END_OF_FRAME : 0));
            putU64(d, 4, sessionId);
            putU32(d, 12, frameSeq);
            putU16(d, 16, i);
            putU16(d, 18, count);
            putU64(d, 20, ptsUs);
            System.arraycopy(frame, offset, d, UDP_HEADER_SIZE, chunk);
            datagrams[i] = d;
        }
        return datagrams;
    }

    // ---- Pairing ----

    public static boolean isValidPin(String pin) {
        if (pin == null || pin.length() != 6) return false;
        for (int i = 0; i < 6; i++) {
            char c = pin.charAt(i);
            if (c < '0' || c > '9') return false;
        }
        return true;
    }

    /** Accepts either a 6-digit ASCII LAN PIN or a passphrase (>= 12 chars, <= 128 UTF-8 bytes, no control chars). */
    public static boolean isValidSecret(String secret) {
        if (secret == null) return false;
        if (isValidPin(secret)) return true;
        if (secret.codePointCount(0, secret.length()) < 12) return false;
        byte[] bytes = secret.getBytes(StandardCharsets.UTF_8);
        if (bytes.length > 128) return false;
        for (byte b : bytes) {
            int u = b & 0xFF;
            if (u < 0x20 || u == 0x7F) return false;
        }
        return true;
    }

    /** Parsed host/IP or WebSocket URL (`wss://...`, or loopback-only `ws://...`). */
    public static final class Endpoint {
        public final String host;
        public final int port;
        public final String path;
        public final boolean useWebSocket;
        public final boolean secure;

        public Endpoint(String host, int port, String path, boolean useWebSocket, boolean secure) {
            this.host = host;
            this.port = port;
            this.path = path == null || path.isEmpty() ? "/" : path;
            this.useWebSocket = useWebSocket;
            this.secure = secure;
        }

        public String displayHost() {
            if (!useWebSocket) {
                return host.indexOf(':') >= 0 ? "[" + host + "]" : host;
            }
            String scheme = secure ? "wss" : "ws";
            String hostText = host.indexOf(':') >= 0 ? "[" + host + "]" : host;
            int defaultPort = secure ? 443 : 80;
            String portText = port == defaultPort ? "" : ":" + port;
            String pathText = "/".equals(path) ? "" : path;
            return scheme + "://" + hostText + portText + pathText;
        }
    }

    public static boolean isLoopbackHost(String rawHost) {
        String host = normalizeHost(rawHost).toLowerCase(java.util.Locale.US);
        return "127.0.0.1".equals(host) || "::1".equals(host) || "localhost".equals(host);
    }

    /** Tunnel traffic crosses the public internet via Cloudflare: reject 6-digit PINs. */
    public static boolean isValidTunnelSecret(String secret) {
        return !isValidPin(secret) && isValidSecret(secret);
    }

    /**
     * Parses either a plain host/IP (`192.168.1.7`, `[fd00::1]`, `macbook.local`) or a WebSocket
     * URL (`wss://...`, or `ws://...` strictly for loopback development/tests). Returns null when
     * malformed, unsupported scheme, or non-loopback `ws://`.
     */
    public static Endpoint parseEndpoint(String raw, int defaultPort) {
        if (raw == null) return null;
        String trimmed = raw.trim();
        if (trimmed.isEmpty()) return null;

        int schemeSep = trimmed.indexOf("://");
        if (schemeSep < 0) {
            String host = normalizeHost(trimmed);
            if (host.isEmpty() || defaultPort < 1 || defaultPort > 65_535) return null;
            return new Endpoint(host, defaultPort, "/", false, false);
        }

        String scheme = trimmed.substring(0, schemeSep).toLowerCase(java.util.Locale.US);
        if (!"wss".equals(scheme) && !"ws".equals(scheme)) return null;
        boolean secure = "wss".equals(scheme);

        String rest = trimmed.substring(schemeSep + 3);
        int pathStart = rest.length();
        int slash = rest.indexOf('/');
        int query = rest.indexOf('?');
        int hash = rest.indexOf('#');
        if (slash >= 0 && slash < pathStart) pathStart = slash;
        if (query >= 0 && query < pathStart) pathStart = query;
        if (hash >= 0 && hash < pathStart) pathStart = hash;

        String authority = rest.substring(0, pathStart);
        if (authority.isEmpty() || authority.indexOf('@') >= 0 || authority.indexOf('\\') >= 0) return null;

        String pathAndQuery = rest.substring(pathStart);
        int fragIdx = pathAndQuery.indexOf('#');
        if (fragIdx >= 0) pathAndQuery = pathAndQuery.substring(0, fragIdx);
        String path;
        if (pathAndQuery.isEmpty()) {
            path = "/";
        } else if (pathAndQuery.startsWith("?")) {
            path = "/" + pathAndQuery;
        } else {
            path = pathAndQuery;
        }
        if (hasUnsafeHttpChar(authority) || hasUnsafeHttpChar(path)) return null;

        String host;
        int port = secure ? 443 : 80;
        if (authority.startsWith("[")) {
            int closeBracket = authority.indexOf(']');
            if (closeBracket <= 1) return null;
            host = authority.substring(1, closeBracket);
            if (closeBracket + 1 < authority.length()) {
                if (authority.charAt(closeBracket + 1) != ':') return null;
                port = parsePort(authority.substring(closeBracket + 2));
                if (port < 1) return null;
            }
        } else {
            int colon = authority.lastIndexOf(':');
            if (colon >= 0) {
                if (authority.indexOf(':') != colon) return null; // unbracketed IPv6 literal
                host = authority.substring(0, colon);
                port = parsePort(authority.substring(colon + 1));
                if (port < 1) return null;
            } else {
                host = authority;
            }
        }

        if (host.isEmpty()) return null;
        if (!secure && !isLoopbackHost(host)) return null;
        return new Endpoint(host, port, path, true, secure);
    }

    private static boolean hasUnsafeHttpChar(String s) {
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c <= 0x20 || c == 0x7F) return true;
        }
        return false;
    }

    private static int parsePort(String raw) {
        if (raw == null || raw.isEmpty()) return -1;
        try {
            int port = Integer.parseInt(raw);
            return (port >= 1 && port <= 65_535) ? port : -1;
        } catch (NumberFormatException e) {
            return -1;
        }
    }

    /** Trims whitespace and strips surrounding brackets from IPv6 literals (`[fd00::1]` -> `fd00::1`). */
    public static String normalizeHost(String raw) {
        if (raw == null) return "";
        String trimmed = raw.trim();
        if (trimmed.length() > 2 && trimmed.startsWith("[") && trimmed.endsWith("]")) {
            return trimmed.substring(1, trimmed.length() - 1);
        }
        return trimmed;
    }

    /**
     * Returns true for hostnames, RFC1918 LAN IPv4, loopback, link-local, CGNAT (100.64.0.0/10),
     * and IPv6 loopback/ULA/link-local addresses. Returns false only for literal public IPs.
     */
    public static boolean isPrivateOrOverlayAddress(String rawHost) {
        String host = normalizeHost(rawHost);
        if (host.isEmpty()) return true;
        int pct = host.indexOf('%');
        if (pct >= 0) host = host.substring(0, pct);

        int[] ipv4 = parseIPv4(host);
        if (ipv4 != null) {
            int a = ipv4[0], b = ipv4[1];
            if (a == 127) return true;
            if (a == 100 && b >= 64 && b <= 127) return true; // CGNAT / overlay VPN
            if (a == 10) return true;
            if (a == 172 && b >= 16 && b <= 31) return true;
            if (a == 192 && b == 168) return true;
            if (a == 169 && b == 254) return true;
            return false;
        }

        if (host.indexOf(':') >= 0) {
            String lower = host.toLowerCase(java.util.Locale.US);
            if ("::1".equals(lower)) return true;
            if (lower.startsWith("fe8") || lower.startsWith("fe9") || lower.startsWith("fea") || lower.startsWith("feb")) {
                return true;
            }
            int colon = lower.indexOf(':');
            if (colon >= 2 && colon <= 4) {
                try {
                    int firstGroup = Integer.parseInt(lower.substring(0, colon), 16);
                    if ((firstGroup & 0xFE00) == 0xFC00) return true; // fc00::/7 ULA
                } catch (NumberFormatException ignored) {
                    // fall through as public/unrecognized literal
                }
            }
            return false;
        }
        return true; // hostname (e.g. macbook.local or DNS name)
    }

    private static int[] parseIPv4(String host) {
        String[] parts = host.split("\\.", -1);
        if (parts.length != 4) return null;
        int[] out = new int[4];
        for (int i = 0; i < 4; i++) {
            if (parts[i].isEmpty() || parts[i].length() > 3) return null;
            int val = 0;
            for (int j = 0; j < parts[i].length(); j++) {
                char c = parts[i].charAt(j);
                if (c < '0' || c > '9') return null;
                val = val * 10 + (c - '0');
            }
            if (val > 255) return null;
            out[i] = val;
        }
        return out;
    }

    /** Decodes MSG_HOST_ROUTES: [count:1] then count × [kind:1][port:u16][hostLen:u16][utf8]. */
    public static java.util.List<HostRoute> decodeHostRoutes(byte[] payload, int length) throws WireFormatException {
        if (length < 1) {
            throw new WireFormatException(WireFormatException.TRUNCATED, "HOST_ROUTES");
        }
        int count = payload[0] & 0xFF;
        if (count > MAX_HOST_ROUTES) {
            throw new WireFormatException(WireFormatException.INVALID_VALUE, "HOST_ROUTES count=" + count);
        }
        java.util.List<HostRoute> out = new java.util.ArrayList<>(count);
        int pos = 1;
        for (int i = 0; i < count; i++) {
            if (pos + 5 > length) {
                throw new WireFormatException(WireFormatException.TRUNCATED, "HOST_ROUTES entry");
            }
            int kind = payload[pos] & 0xFF;
            int port = u16(payload, pos + 1);
            int hostLen = u16(payload, pos + 3);
            pos += 5;
            if (kind > ROUTE_USB || port < 1 || hostLen < 1 || hostLen > MAX_HOST_ROUTE_BYTES || pos + hostLen > length) {
                throw new WireFormatException(WireFormatException.INVALID_VALUE, "HOST_ROUTES entry");
            }
            String host = normalizeHost(new String(payload, pos, hostLen, StandardCharsets.UTF_8));
            pos += hostLen;
            if (host.isEmpty() || host.indexOf('\r') >= 0 || host.indexOf('\n') >= 0) {
                throw new WireFormatException(WireFormatException.INVALID_VALUE, "HOST_ROUTES host");
            }
            if (kind == ROUTE_WSS) {
                Endpoint ep = parseEndpoint(host, port);
                if (ep == null || !ep.useWebSocket || !ep.secure) {
                    throw new WireFormatException(WireFormatException.INVALID_VALUE, "HOST_ROUTES wss");
                }
            } else if (kind == ROUTE_USB && !isLoopbackHost(host)) {
                throw new WireFormatException(WireFormatException.INVALID_VALUE, "HOST_ROUTES usb");
            }
            out.add(new HostRoute(kind, host, port));
        }
        return out;
    }

    /** HMAC-SHA256(key = UTF-8(pin), message = nonce || "revdesk-v1"). */
    public static byte[] computeAuthProof(String pin, byte[] nonce) {
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(pin.getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
            mac.update(nonce);
            mac.update(AUTH_SUFFIX);
            return mac.doFinal();
        } catch (GeneralSecurityException e) {
            throw new IllegalStateException("HmacSHA256 unavailable", e);
        }
    }

    // ---- H.264 Annex-B ----

    public static int nalType(byte nalHeader) {
        return nalHeader & 0x1F;
    }

    public static byte[] toAnnexB(byte[] nal) {
        byte[] out = new byte[4 + nal.length];
        out[3] = 1;
        System.arraycopy(nal, 0, out, 4, nal.length);
        return out;
    }

    /**
     * Finds the SPS and PPS that precede the first slice of an Annex-B access unit and returns
     * them with 4-byte start codes ({csd-0, csd-1}), or null if the unit carries none.
     */
    public static byte[][] extractParameterSets(byte[] data, int length) {
        return extractParameterSets(data, 0, length);
    }

    public static byte[][] extractParameterSets(byte[] data, int offset, int length) {
        byte[] sps = null;
        byte[] pps = null;
        int end = offset + length;
        int startCode = nextStartCode(data, offset, end);
        while (startCode >= 0) {
            int nalStart = startCode + 3;
            int next = nextStartCode(data, nalStart, end);
            int nalEnd = next < 0 ? end : next;
            while (nalEnd > nalStart && data[nalEnd - 1] == 0) nalEnd--; // zero byte of a 4-byte start code
            if (nalEnd > nalStart) {
                int type = nalType(data[nalStart]);
                if (type >= 1 && type <= 5) break; // slices follow the parameter sets
                byte[] nal = new byte[4 + nalEnd - nalStart];
                nal[3] = 1;
                System.arraycopy(data, nalStart, nal, 4, nalEnd - nalStart);
                if (type == NAL_SPS && sps == null) sps = nal;
                if (type == NAL_PPS && pps == null) pps = nal;
                if (sps != null && pps != null) return new byte[][] {sps, pps};
            }
            startCode = next;
        }
        return null;
    }

    private static int nextStartCode(byte[] d, int from, int end) {
        for (int i = from; i + 2 < end; i++) {
            if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) return i;
        }
        return -1;
    }
}
