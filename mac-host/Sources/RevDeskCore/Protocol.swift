import CoreGraphics
import CryptoKit
import Foundation
import Security

// Wire protocol v1 shared with the Android client (android-app/.../Protocol.java).
// All multi-byte integers are big-endian. Keep both files byte-for-byte in sync.

public enum ProtocolConstants {
    public static let tcpMagic: [UInt8] = [0x54, 0x4D]  // "TM"
    public static let udpMagic: [UInt8] = [0x54, 0x56]  // "TV"
    public static let version: UInt8 = 0x01

    public static let tcpHeaderSize = 8
    /// Upper bound for every control message except TCP_VIDEO_FRAME.
    public static let maxTcpPayload = 65_536

    public static let udpHeaderSize = 28
    /// Whole datagram, kept below the 1500-byte Wi-Fi MTU so IP never fragments.
    public static let maxUdpDatagram = 1_200
    public static let maxUdpPayload = maxUdpDatagram - udpHeaderSize  // 1_172
    public static let maxFragments = 1_024
    /// Largest encoded frame we will ship; the Android reassembly buffer is pre-allocated to this.
    public static let maxFrameBytes = maxFragments * maxUdpPayload  // 1_200_128
    /// TCP fallback carries whole frames, so its bound is the frame bound plus the 13-byte header.
    public static let maxTcpVideoPayload = TcpVideoFrameHeader.size + maxFrameBytes

    public static let defaultPort: UInt16 = 47_910
    public static let serviceType = "_revdesk._tcp"
    public static let minIdrIntervalNs: UInt64 = 150_000_000
    public static let authMessageSuffix = Data("revdesk-v1".utf8)

    public static let validFps: Set<Int> = [15, 30, 60]
    public static let bitrateRangeKbps = 500...12_000
    public static let widthRange = 320...2_560
    public static let heightRange = 240...1_600
    public static let defaultWidth = 1_280
    public static let defaultHeight = 800
    public static let defaultFps = 60
    public static let defaultBitrateKbps = 2_500
}

public enum ControlMessageType: UInt8, Sendable {
    case hello = 0x01
    case challenge = 0x02
    case authProof = 0x03
    case authOk = 0x04
    case authFail = 0x05
    case videoConfig = 0x06
    case requestIdr = 0x07
    case updateParams = 0x08
    case ping = 0x09
    case pong = 0x0A
    case tcpVideoFrame = 0x0B
    case disconnect = 0x0C
    /// Touch input, tablet → host. Only sent after AUTH_OK reported touch as usable.
    case inputPointer = 0x0D
    case inputScroll = 0x0E
    /// Host → tablet: the touch input state changed (only to tablets that declared touch input).
    case inputStatus = 0x0F
    /// Three-finger swipe gesture, tablet → host (Mission Control / App Exposé / Spaces).
    case inputSwipe = 0x10
    /// Relative cursor motion (trackpad mode), tablet → host.
    case inputMoveRel = 0x11
    /// Staged UTF-8 text typed on the tablet's virtual keyboard bar, tablet → host.
    case inputText = 0x12
    /// Special key press (Return / Backspace / Tab / Escape), tablet → host.
    case inputKey = 0x13
    /// Host → tablet: a text input gained focus after a tablet click, open virtual keyboard bar.
    case showKeyboard = 0x14
    /// Audio streaming toggle, tablet → host (1 byte: 0 = off, 1 = on).
    case setAudio = 0x15
    /// Self-contained IMA-ADPCM audio frame for TCP fallback, host → tablet.
    case tcpAudioFrame = 0x16
    /// Host → tablet: audio streaming state changed (1 byte: AudioState).
    case audioStatus = 0x17
    /// Lock or unlock the Mac's own keyboard and trackpad, tablet → host (1 byte: 0 = unlock, 1 = lock).
    /// Only sent after the host reported a lock state other than `.unavailable`.
    case setInputLock = 0x18
    /// Host → tablet: local input lock state changed (InputLockStatusPayload). Only to tablets that
    /// declared CAP_INPUT_LOCK: older ones reject unknown message types.
    case inputLockStatus = 0x19
    /// Three-finger swipe that follows the fingers, tablet → host (InputSwipeTrackPayload). Only
    /// sent after the host sent `inputFeatures` with `.swipeTracking`: older hosts drop the
    /// connection on an unknown message type.
    case inputSwipeTrack = 0x1A
    /// Host → tablet: what this host understands beyond v1 touch input (InputFeaturesPayload).
    /// Only to tablets that declared `.swipeTracking`: older ones reject unknown message types.
    case inputFeatures = 0x1B
    /// A physical key (Bluetooth / USB keyboard on the tablet) pressed or released, tablet → host
    /// (InputHardwareKeyPayload). Only sent after the host sent `inputFeatures` with
    /// `.hardwareKeyboard`: older hosts drop the connection on an unknown message type.
    case inputHardwareKey = 0x1C
    /// Raw relative motion, buttons and wheel of a physical mouse on the tablet, tablet → host
    /// (InputMouseRelPayload). Only after the host sent `inputFeatures` with `.mouseRelative`.
    case inputMouseRel = 0x1D
    /// Host → tablet: start (1) or stop (0) sending the tablet's microphone (1 byte). Only to
    /// tablets that declared `.microphone`: older ones reject unknown message types.
    case micRequest = 0x1E
    /// Tablet → host: one mono IMA-ADPCM microphone frame (`MicFrameCodec`). Only after `micRequest`.
    case micFrame = 0x1F
    /// Tablet → host: microphone state (1 byte: MicState). Only after `micRequest`.
    case micStatus = 0x20
    /// Tablet → host: the TCP video frame with this sequence number reached the tablet's decoder
    /// (VideoAckPayload). Only after `inputFeatures` with `.videoAck`: older hosts drop the
    /// connection on an unknown message type.
    case videoAck = 0x21
    /// Host → tablet: start or stop the tablet's camera (CameraRequestPayload). Only to tablets that
    /// declared `.camera`: older ones reject unknown message types.
    case cameraRequest = 0x22
    /// Tablet → host: one H.264 access unit from the camera (CameraFramePayload). Only after `cameraRequest`.
    case cameraFrame = 0x23
    /// Tablet → host: camera state (CameraStatusPayload). Only after `cameraRequest`.
    case cameraStatus = 0x24
    // Remote files and terminal (RemoteProtocol.swift). Only to and from tablets that declared
    // `ClientCapabilitiesExt.remoteAccess`; the host serves them only while `remoteStatus` allowed it.
    /// Host → tablet: whether file access and the terminal are allowed now (RemoteStatusPayload).
    case remoteStatus = 0x25
    /// Tablet → host: one file operation (RemoteFileRequest).
    case fileRequest = 0x26
    /// Host → tablet: the answer to a `fileRequest`, or a later event of it (RemoteFileResponse).
    case fileResponse = 0x27
    /// Either way: one piece of a download or upload (FileChunkPayload).
    case fileChunk = 0x28
    /// Either way: how many bytes of a transfer the receiver has stored (FileAckPayload).
    case fileAck = 0x29
    /// Either way: terminal bytes, keystrokes to the Mac's shell or its output back (TerminalDataPayload).
    case terminalData = 0x2A
    /// Either way: open / resize / close a terminal, or the host's opened / exited (TerminalControlPayload).
    case terminalControl = 0x2B
    /// Tablet → host: stop or resume the video while the tablet does not show it (its file / terminal
    /// page, or the app out of sight); the session stays up meanwhile.
    case setVideoPaused = 0x2C
    /// Host → tablet: whether the Mac takes the tablet's clipboard now (ClipboardStatusPayload). Only to
    /// tablets that declared `ClientCapabilitiesExt.clipboard`: older ones reject unknown message types.
    case clipboardStatus = 0x2D
    /// Tablet → host: what the tablet copied, for the Mac's clipboard (ClipboardDataPayload). Only after
    /// `clipboardStatus` said the Mac takes it: older hosts drop the connection on an unknown type.
    case clipboardData = 0x2E
    /// Host → tablet: the live routes (USB/LAN/VPN/WSS) this host is currently reachable on
    /// (HostRoutesPayload). Only to tablets that declared `ClientCapabilitiesExt.hostRoutes`.
    case hostRoutes = 0x2F
}

/// Optional trailing HELLO byte: what the tablet can do besides showing video. Hosts that predate
/// it ignore the byte, and a HELLO without it decodes as no capabilities, so either side may be
/// older than the other.
public struct ClientCapabilities: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let touchInput = ClientCapabilities(rawValue: 1 << 0)
    public static let audio = ClientCapabilities(rawValue: 1 << 1)
    // 1 << 2 is remembered pairing (DevicePairing.swift).
    public static let inputLock = ClientCapabilities(rawValue: 1 << 3)
    /// The tablet can stream a three-finger swipe as it moves (`inputSwipeTrack`).
    public static let swipeTracking = ClientCapabilities(rawValue: 1 << 4)
    /// The tablet can forward a physical keyboard key by key (`inputHardwareKey`).
    public static let hardwareKeyboard = ClientCapabilities(rawValue: 1 << 5)
    /// The tablet can forward a physical mouse as raw relative motion (`inputMouseRel`).
    public static let mouseRelative = ClientCapabilities(rawValue: 1 << 6)
    /// The tablet can stream its microphone to the Mac (`micRequest` / `micFrame` / `micStatus`).
    public static let microphone = ClientCapabilities(rawValue: 1 << 7)
}

/// Second optional HELLO byte, after `ClientCapabilities` ran out of bits. It follows the
/// `HelloIdentity` (so it needs one); a HELLO without it decodes as none, and hosts that predate it
/// ignore it.
public struct ClientCapabilitiesExt: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The tablet can stream its camera to the Mac (`cameraRequest` / `cameraFrame` / `cameraStatus`).
    public static let camera = ClientCapabilitiesExt(rawValue: 1 << 0)
    /// The tablet has the file manager and terminal page (`fileRequest`, `terminalControl`, …).
    public static let remoteAccess = ClientCapabilitiesExt(rawValue: 1 << 1)
    /// The tablet can send what it copied to the Mac's clipboard (`clipboardStatus` / `clipboardData`).
    public static let clipboard = ClientCapabilitiesExt(rawValue: 1 << 2)
    /// The tablet accepts live multi-route updates (`hostRoutes`) so pairing on one route enables all.
    public static let hostRoutes = ClientCapabilitiesExt(rawValue: 1 << 3)
}

/// Which of the tablet's cameras to stream.
public enum CameraFacing: UInt8, Sendable {
    case front = 0
    case back = 1

    public init(wire: UInt8) { self = CameraFacing(rawValue: wire) ?? .front }
}

/// The tablet's camera as it reports it (`cameraStatus`).
public enum CameraState: UInt8, Sendable {
    case off = 0
    case active = 1
    /// The tablet's user did not allow RevDesk to use the camera.
    case denied = 2
    /// No such camera, or Android could not open it (another app may hold it).
    case unavailable = 3

    public init(wire: UInt8) { self = CameraState(rawValue: wire) ?? .unavailable }
}

/// Host → tablet (`cameraRequest`): 7 bytes.
public struct CameraRequestPayload: Equatable, Sendable {
    public static let size = 7
    public var enabled: Bool
    public var facing: CameraFacing
    /// The shorter side the tablet aims for (720 asks for 1280×720 on a 16:9 sensor).
    public var shortSide: UInt16
    public var fps: UInt8
    public var bitrateKbps: UInt16

    public init(enabled: Bool, facing: CameraFacing = .front, shortSide: UInt16 = 720, fps: UInt8 = 30,
                bitrateKbps: UInt16 = 2_500) {
        self.enabled = enabled
        self.facing = facing
        self.shortSide = shortSide
        self.fps = fps
        self.bitrateKbps = bitrateKbps
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u8(enabled ? 1 : 0)
        w.u8(facing.rawValue)
        w.u16(shortSide)
        w.u8(fps)
        w.u16(bitrateKbps)
        return w.data
    }

    public static func decode(_ data: Data) throws -> CameraRequestPayload {
        var r = ByteReader(data)
        let raw = try r.u8()
        guard raw == 0 || raw == 1 else { throw ProtocolError.invalidValue("cameraRequest=\(raw)") }
        return CameraRequestPayload(enabled: raw == 1, facing: CameraFacing(wire: try r.u8()), shortSide: try r.u16(),
                                    fps: try r.u8(), bitrateKbps: try r.u16())
    }
}

/// Tablet → host (`cameraFrame`): flags, presentation time, then one Annex-B access unit.
public struct CameraFramePayload: Equatable, Sendable {
    public static let headerSize = 9
    /// Large enough for a keyframe at the bitrates `CameraRequestPayload` asks for.
    public static let maxSize = 1 << 20
    public static let flagKeyframe: UInt8 = 1 << 0
    public var flags: UInt8
    public var ptsUs: UInt64
    public var annexB: Data

    public init(flags: UInt8, ptsUs: UInt64, annexB: Data) {
        self.flags = flags
        self.ptsUs = ptsUs
        self.annexB = annexB
    }

    public var isKeyframe: Bool { flags & Self.flagKeyframe != 0 }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.headerSize + annexB.count)
        w.u8(flags)
        w.u64(ptsUs)
        w.bytes(annexB)
        return w.data
    }

    public static func decode(_ data: Data) throws -> CameraFramePayload {
        var r = ByteReader(data)
        let flags = try r.u8(), pts = try r.u64()
        let start = data.startIndex + headerSize
        return CameraFramePayload(flags: flags, ptsUs: pts, annexB: Data(data[start...]))
    }
}

/// Tablet → host (`cameraStatus`): 7 bytes.
public struct CameraStatusPayload: Equatable, Sendable {
    public static let size = 7
    public var state: CameraState
    public var facing: CameraFacing
    /// Encoded size, as the sensor delivers it (before `rotationDegrees`).
    public var width: UInt16
    public var height: UInt16
    /// Clockwise turn (0, 90, 180, 270) that shows the picture upright for how the tablet is held.
    public var rotationDegrees: Int

    public init(state: CameraState, facing: CameraFacing = .front, width: UInt16 = 0, height: UInt16 = 0,
                rotationDegrees: Int = 0) {
        self.state = state
        self.facing = facing
        self.width = width
        self.height = height
        self.rotationDegrees = ((rotationDegrees % 360) + 360) % 360 / 90 * 90
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u8(state.rawValue)
        w.u8(facing.rawValue)
        w.u16(width)
        w.u16(height)
        w.u8(UInt8(rotationDegrees / 90))
        return w.data
    }

    public static func decode(_ data: Data) throws -> CameraStatusPayload {
        var r = ByteReader(data)
        let state = CameraState(wire: try r.u8())
        guard r.remaining >= 6 else { return CameraStatusPayload(state: state) }
        return CameraStatusPayload(state: state, facing: CameraFacing(wire: try r.u8()), width: try r.u16(),
                                   height: try r.u16(), rotationDegrees: Int(try r.u8() & 3) * 90)
    }
}

/// The tablet's microphone as it reports it (`micStatus`).
public enum MicState: UInt8, Sendable {
    case off = 0
    case active = 1
    /// The tablet's user did not allow RevDesk to record audio.
    case denied = 2
    /// No microphone, or Android could not open it.
    case unavailable = 3

    public init(wire: UInt8) { self = MicState(rawValue: wire) ?? .unavailable }
}

public struct MicRequestPayload: Equatable, Sendable {
    public static let size = 1
    public var enabled: Bool

    public init(enabled: Bool) { self.enabled = enabled }

    public func encode() -> Data { Data([enabled ? 1 : 0]) }

    public static func decode(_ data: Data) throws -> MicRequestPayload {
        var r = ByteReader(data)
        let raw = try r.u8()
        guard raw == 0 || raw == 1 else { throw ProtocolError.invalidValue("micRequest=\(raw)") }
        return MicRequestPayload(enabled: raw == 1)
    }
}

public struct MicStatusPayload: Equatable, Sendable {
    public static let size = 1
    public var state: MicState

    public init(state: MicState) { self.state = state }

    public func encode() -> Data { Data([state.rawValue]) }

    public static func decode(_ data: Data) throws -> MicStatusPayload {
        var r = ByteReader(data)
        return MicStatusPayload(state: MicState(wire: try r.u8()))
    }
}

/// Host → tablet bit mask (`inputFeatures`).
public struct HostInputFeatures: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The host takes `inputSwipeTrack` and moves Spaces / Mission Control with the fingers.
    public static let swipeTracking = HostInputFeatures(rawValue: 1 << 0)
    /// The host takes `inputHardwareKey` and presses the key on macOS.
    public static let hardwareKeyboard = HostInputFeatures(rawValue: 1 << 1)
    /// The host takes `inputMouseRel` and moves the macOS cursor across every display.
    public static let mouseRelative = HostInputFeatures(rawValue: 1 << 2)
    /// The host paces TCP video by `videoAck`, so the tablet should send one per TCP video frame.
    public static let videoAck = HostInputFeatures(rawValue: 1 << 3)
}

/// Whether the Mac's own keyboard, trackpad and mouse are locked while the tablet drives it.
public enum InputLockState: UInt8, Sendable {
    /// No lock possible: the tablet's touches do not reach macOS, so locking would leave nobody in control.
    case unavailable = 0
    case unlocked = 1
    case locked = 2
    /// Locked, but macOS Secure Input (a password field, Terminal's Secure Keyboard Entry) lets
    /// the Mac's keyboard through and hides Ctrl+C from the lock; trackpad and mouse stay locked.
    case lockedKeyboardOpen = 3

    public init(wire: UInt8) { self = InputLockState(rawValue: wire) ?? .unavailable }

    public var isLocked: Bool { self == .locked || self == .lockedKeyboardOpen }
}

/// Why the lock state last changed, so the tablet can say who unlocked the Mac.
public enum InputLockReason: UInt8, Sendable {
    case none = 0
    case tablet = 1
    /// Ctrl+C on the Mac's own keyboard.
    case macShortcut = 2
    /// Five quick clicks on the Mac's trackpad or mouse (works under Secure Input too).
    case macClicks = 3
    /// Unlocked from the RevDesk menu bar popover.
    case menuBar = 4
    /// macOS disabled the event tap and it could not be re-enabled, or Accessibility was revoked.
    case tapFailed = 5
    /// Touch input stopped reaching macOS (permission, setting, host stopping).
    case inputUnavailable = 6
    /// `revdesk-host --lock-test` reached its time limit.
    case timeLimit = 7

    public init(wire: UInt8) { self = InputLockReason(rawValue: wire) ?? .none }
}

/// Whether the host can capture and send system audio. Optional trailing AUTH_OK byte (byte 15),
/// absent from older hosts (which means `.unavailable`), then AUDIO_STATUS whenever it changes.
public enum AudioState: UInt8, Sendable {
    case unavailable = 0
    case off = 1
    case active = 2

    public init(wire: UInt8) { self = AudioState(rawValue: wire) ?? .unavailable }
}

/// Whether touches on the tablet drive the Mac's pointer. Optional trailing AUTH_OK byte (absent
/// from older hosts, which means `.unavailable`), then INPUT_STATUS whenever it changes.
public enum InputState: UInt8, Sendable {
    /// Host without touch support, started with --no-input, or a tablet that did not ask for it.
    case unavailable = 0
    /// macOS has not granted Accessibility (post events) to the app that runs revdesk-host.
    case needsPermission = 1
    case active = 2
    /// --test-pattern: touches are logged by the host, never posted to macOS.
    case dryRun = 3

    /// Unknown future values read as unavailable rather than failing the session.
    public init(wire: UInt8) { self = InputState(rawValue: wire) ?? .unavailable }

    public var acceptsInput: Bool { self == .active || self == .dryRun }
}

public enum TransportMode: UInt8, Sendable {
    case udp = 0
    case tcp = 1
}

public enum AuthFailReason: UInt8, Sendable {
    case badPin = 1
    case badVersion = 2
    case busy = 3
    case rateLimited = 4
}

public enum ProtocolError: Error, Equatable {
    case invalidMagic
    case unsupportedVersion(UInt8)
    case unknownMessageType(UInt8)
    case payloadTooLarge(Int)
    case truncated
    case invalidValue(String)
}

// MARK: - Big-endian byte helpers

public struct ByteWriter {
    public private(set) var data: Data

    public init(capacity: Int = 0) {
        data = Data()
        data.reserveCapacity(capacity)
    }

    public mutating func u8(_ value: UInt8) { data.append(value) }

    public mutating func u16(_ value: UInt16) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    public mutating func u32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { data.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }

    public mutating func u64(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8((value >> UInt64(shift)) & 0xFF)) }
    }

    public mutating func i16(_ value: Int16) { u16(UInt16(bitPattern: value)) }

    public mutating func i32(_ value: Int32) { u32(UInt32(bitPattern: value)) }

    public mutating func bytes<C: Collection>(_ bytes: C) where C.Element == UInt8 { data.append(contentsOf: bytes) }
}

public struct ByteReader {
    private let data: Data
    private var position: Data.Index

    public init(_ data: Data) {
        self.data = data
        position = data.startIndex
    }

    public var remaining: Int { data.endIndex - position }

    private mutating func take(_ count: Int) throws -> Data.SubSequence {
        guard count >= 0, remaining >= count else { throw ProtocolError.truncated }
        defer { position += count }
        return data[position..<(position + count)]
    }

    public mutating func u8() throws -> UInt8 { try take(1).first! }

    public mutating func u16() throws -> UInt16 {
        try take(2).reduce(0) { ($0 << 8) | UInt16($1) }
    }

    public mutating func u32() throws -> UInt32 {
        try take(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    public mutating func u64() throws -> UInt64 {
        try take(8).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    public mutating func i16() throws -> Int16 { Int16(bitPattern: try u16()) }

    public mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }

    public mutating func bytes(_ count: Int) throws -> Data { Data(try take(count)) }

    public mutating func rest() -> Data { (try? bytes(remaining)) ?? Data() }
}

// MARK: - TCP control framing

/// `[magic "TM":2][version:1][type:1][length:u32][payload]`
public struct ControlFrame: Equatable {
    public var type: ControlMessageType
    public var payload: Data

    public init(type: ControlMessageType, payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    public static func maxPayload(for type: ControlMessageType) -> Int {
        switch type {
        case .tcpVideoFrame: return ProtocolConstants.maxTcpVideoPayload
        case .cameraFrame: return CameraFramePayload.maxSize
        default: return ProtocolConstants.maxTcpPayload
        }
    }

    public func encode() -> Data {
        var writer = ByteWriter(capacity: ProtocolConstants.tcpHeaderSize + payload.count)
        writer.bytes(ProtocolConstants.tcpMagic)
        writer.u8(ProtocolConstants.version)
        writer.u8(type.rawValue)
        writer.u32(UInt32(payload.count))
        writer.bytes(payload)
        return writer.data
    }

    /// Returns `nil` while the buffer holds less than one whole frame. Throws as soon as the header
    /// is invalid, so a hostile length is rejected before anything is buffered for it.
    public static func decode(from buffer: Data) throws -> (frame: ControlFrame, bytesConsumed: Int)? {
        guard buffer.count >= ProtocolConstants.tcpHeaderSize else {
            // Fail fast on garbage even before the header is complete.
            for (offset, byte) in buffer.prefix(2).enumerated() where byte != ProtocolConstants.tcpMagic[offset] {
                throw ProtocolError.invalidMagic
            }
            return nil
        }
        var reader = ByteReader(buffer)
        guard try reader.u8() == ProtocolConstants.tcpMagic[0], try reader.u8() == ProtocolConstants.tcpMagic[1] else {
            throw ProtocolError.invalidMagic
        }
        let version = try reader.u8()
        guard version == ProtocolConstants.version else { throw ProtocolError.unsupportedVersion(version) }
        let rawType = try reader.u8()
        guard let type = ControlMessageType(rawValue: rawType) else { throw ProtocolError.unknownMessageType(rawType) }
        let length = Int(try reader.u32())
        guard length <= maxPayload(for: type) else { throw ProtocolError.payloadTooLarge(length) }
        guard reader.remaining >= length else { return nil }
        let payload = try reader.bytes(length)
        return (ControlFrame(type: type, payload: payload), ProtocolConstants.tcpHeaderSize + length)
    }
}

// MARK: - Control payloads

public struct HelloPayload: Equatable {
    /// 10 bytes from v1's first release, plus the optional capabilities byte. `HelloIdentity`
    /// follows it, and `capabilitiesExt` follows the identity (only the tablet writes those).
    public static let size = 11
    public var udpPort: UInt16
    public var width: UInt16
    public var height: UInt16
    public var fps: UInt8
    public var bitrateKbps: UInt16
    public var transport: TransportMode
    public var capabilities: ClientCapabilities
    public var capabilitiesExt: ClientCapabilitiesExt

    public init(
        udpPort: UInt16, width: UInt16, height: UInt16, fps: UInt8, bitrateKbps: UInt16, transport: TransportMode,
        capabilities: ClientCapabilities = [], capabilitiesExt: ClientCapabilitiesExt = []
    ) {
        self.udpPort = udpPort
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.transport = transport
        self.capabilities = capabilities
        self.capabilitiesExt = capabilitiesExt
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u16(udpPort)
        w.u16(width)
        w.u16(height)
        w.u8(fps)
        w.u16(bitrateKbps)
        w.u8(transport.rawValue)
        w.u8(capabilities.rawValue)
        return w.data
    }

    public static func decode(_ data: Data) throws -> HelloPayload {
        var r = ByteReader(data)
        let udpPort = try r.u16(), width = try r.u16(), height = try r.u16()
        let fps = try r.u8(), bitrate = try r.u16(), rawTransport = try r.u8()
        guard let transport = TransportMode(rawValue: rawTransport) else {
            throw ProtocolError.invalidValue("transport=\(rawTransport)")
        }
        let capabilities = ClientCapabilities(rawValue: r.remaining > 0 ? try r.u8() : 0)
        var capabilitiesExt: ClientCapabilitiesExt = []
        if r.remaining > HelloIdentity.idSize {
            _ = try r.bytes(HelloIdentity.idSize)
            let nameLen = Int(try r.u8())
            if r.remaining > nameLen {
                _ = try r.bytes(nameLen)
                capabilitiesExt = ClientCapabilitiesExt(rawValue: try r.u8())
            }
        }
        return HelloPayload(
            udpPort: udpPort, width: width, height: height, fps: fps, bitrateKbps: bitrate, transport: transport,
            capabilities: capabilities, capabilitiesExt: capabilitiesExt)
    }
}

public struct AuthOkPayload: Equatable {
    /// 14 bytes from v1's first release, plus optional input state (14) and audio state (15).
    public static let size = 16
    public var sessionId: UInt64
    public var width: UInt16
    public var height: UInt16
    public var fps: UInt8
    public var transport: TransportMode
    public var inputState: InputState
    public var audioState: AudioState

    public init(
        sessionId: UInt64, width: UInt16, height: UInt16, fps: UInt8, transport: TransportMode,
        inputState: InputState = .unavailable, audioState: AudioState = .unavailable
    ) {
        self.sessionId = sessionId
        self.width = width
        self.height = height
        self.fps = fps
        self.transport = transport
        self.inputState = inputState
        self.audioState = audioState
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u64(sessionId)
        w.u16(width)
        w.u16(height)
        w.u8(fps)
        w.u8(transport.rawValue)
        w.u8(inputState.rawValue)
        w.u8(audioState.rawValue)
        return w.data
    }

    public static func decode(_ data: Data) throws -> AuthOkPayload {
        var r = ByteReader(data)
        let sessionId = try r.u64(), width = try r.u16(), height = try r.u16(), fps = try r.u8(), raw = try r.u8()
        guard let transport = TransportMode(rawValue: raw) else { throw ProtocolError.invalidValue("transport=\(raw)") }
        let inputState = InputState(wire: r.remaining > 0 ? try r.u8() : 0)
        let audioState = AudioState(wire: r.remaining > 0 ? try r.u8() : 0)
        return AuthOkPayload(
            sessionId: sessionId, width: width, height: height, fps: fps, transport: transport,
            inputState: inputState, audioState: audioState)
    }
}

public struct SetAudioPayload: Equatable, Sendable {
    public static let size = 1
    public var enabled: Bool

    public init(enabled: Bool) { self.enabled = enabled }

    public func encode() -> Data { Data([enabled ? 1 : 0]) }

    public static func decode(_ data: Data) throws -> SetAudioPayload {
        var r = ByteReader(data)
        let raw = try r.u8()
        guard raw == 0 || raw == 1 else { throw ProtocolError.invalidValue("setAudio=\(raw)") }
        return SetAudioPayload(enabled: raw == 1)
    }
}

public struct AudioStatusPayload: Equatable, Sendable {
    public static let size = 1
    public var state: AudioState

    public init(state: AudioState) { self.state = state }

    public func encode() -> Data { Data([state.rawValue]) }

    public static func decode(_ data: Data) throws -> AudioStatusPayload {
        var r = ByteReader(data)
        return AudioStatusPayload(state: AudioState(wire: try r.u8()))
    }
}

public struct SetInputLockPayload: Equatable, Sendable {
    public static let size = 1
    public var locked: Bool

    public init(locked: Bool) { self.locked = locked }

    public func encode() -> Data { Data([locked ? 1 : 0]) }

    public static func decode(_ data: Data) throws -> SetInputLockPayload {
        var r = ByteReader(data)
        let raw = try r.u8()
        guard raw == 0 || raw == 1 else { throw ProtocolError.invalidValue("setInputLock=\(raw)") }
        return SetInputLockPayload(locked: raw == 1)
    }
}

/// [state:1][reason:1]. A payload without the reason byte decodes as `.none`.
public struct InputLockStatusPayload: Equatable, Sendable {
    public static let size = 2
    public var state: InputLockState
    public var reason: InputLockReason

    public init(state: InputLockState, reason: InputLockReason = .none) {
        self.state = state
        self.reason = reason
    }

    public func encode() -> Data { Data([state.rawValue, reason.rawValue]) }

    public static func decode(_ data: Data) throws -> InputLockStatusPayload {
        var r = ByteReader(data)
        let state = InputLockState(wire: try r.u8())
        let reason = InputLockReason(wire: r.remaining > 0 ? try r.u8() : 0)
        return InputLockStatusPayload(state: state, reason: reason)
    }
}

/// SPS / PPS as raw NAL units (no start code).
public struct VideoConfigPayload: Equatable {
    public var sps: Data
    public var pps: Data

    public init(sps: Data, pps: Data) {
        self.sps = sps
        self.pps = pps
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 4 + sps.count + pps.count)
        w.u16(UInt16(sps.count))
        w.bytes(sps)
        w.u16(UInt16(pps.count))
        w.bytes(pps)
        return w.data
    }

    public static func decode(_ data: Data) throws -> VideoConfigPayload {
        var r = ByteReader(data)
        let sps = try r.bytes(Int(try r.u16()))
        let pps = try r.bytes(Int(try r.u16()))
        guard !sps.isEmpty, !pps.isEmpty else { throw ProtocolError.invalidValue("empty parameter set") }
        return VideoConfigPayload(sps: sps, pps: pps)
    }
}

public struct RequestIdrPayload: Equatable {
    public var lastGoodSeq: UInt32

    public init(lastGoodSeq: UInt32) { self.lastGoodSeq = lastGoodSeq }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 4)
        w.u32(lastGoodSeq)
        return w.data
    }

    public static func decode(_ data: Data) throws -> RequestIdrPayload {
        var r = ByteReader(data)
        return RequestIdrPayload(lastGoodSeq: try r.u32())
    }
}

public struct VideoAckPayload: Equatable, Sendable {
    public static let size = 4
    public var frameSeq: UInt32

    public init(frameSeq: UInt32) { self.frameSeq = frameSeq }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u32(frameSeq)
        return w.data
    }

    public static func decode(_ data: Data) throws -> VideoAckPayload {
        var r = ByteReader(data)
        return VideoAckPayload(frameSeq: try r.u32())
    }
}

public struct UpdateParamsPayload: Equatable {
    public var fps: UInt8
    public var bitrateKbps: UInt16

    public init(fps: UInt8, bitrateKbps: UInt16) {
        self.fps = fps
        self.bitrateKbps = bitrateKbps
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 3)
        w.u8(fps)
        w.u16(bitrateKbps)
        return w.data
    }

    public static func decode(_ data: Data) throws -> UpdateParamsPayload {
        var r = ByteReader(data)
        return UpdateParamsPayload(fps: try r.u8(), bitrateKbps: try r.u16())
    }

    /// Server-side bounds: fps ∈ {15, 30, 60}, bitrate ∈ 500...12000 kbps.
    public func validated() throws -> UpdateParamsPayload {
        guard ProtocolConstants.validFps.contains(Int(fps)) else { throw ProtocolError.invalidValue("fps=\(fps)") }
        guard ProtocolConstants.bitrateRangeKbps.contains(Int(bitrateKbps)) else {
            throw ProtocolError.invalidValue("bitrateKbps=\(bitrateKbps)")
        }
        return self
    }
}

public struct PingPayload: Equatable {
    public var timestampMs: UInt64

    public init(timestampMs: UInt64) { self.timestampMs = timestampMs }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 8)
        w.u64(timestampMs)
        return w.data
    }

    public static func decode(_ data: Data) throws -> PingPayload {
        var r = ByteReader(data)
        return PingPayload(timestampMs: try r.u64())
    }
}

// MARK: - Touch input

public enum PointerAction: UInt8, Sendable {
    /// Moves the pointer; with a button held this is a drag.
    case move = 0
    case down = 1
    case up = 2
    /// Press / release at the Mac's current cursor position (trackpad mode; x/y ignored).
    case downHere = 3
    case upHere = 4
    /// Starts a trackpad tap-and-drag at the current cursor with clickState 1 (avoids double-click side effects).
    case downDragHere = 5
}

public enum PointerButton: UInt8, Sendable {
    case left = 0
    case right = 1
}

/// Positions are fractions of the video frame: 0 = left/top edge, 65535 = right/bottom edge, so
/// the host maps them onto the display whatever its size or HiDPI mode.
public struct InputPointerPayload: Equatable, Sendable {
    public static let size = 6
    public var action: PointerAction
    public var button: PointerButton
    public var x: UInt16
    public var y: UInt16

    public init(action: PointerAction, button: PointerButton, x: UInt16, y: UInt16) {
        self.action = action
        self.button = button
        self.x = x
        self.y = y
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u8(action.rawValue)
        w.u8(button.rawValue)
        w.u16(x)
        w.u16(y)
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputPointerPayload {
        var r = ByteReader(data)
        let rawAction = try r.u8(), rawButton = try r.u8()
        guard let action = PointerAction(rawValue: rawAction) else { throw ProtocolError.invalidValue("pointer action=\(rawAction)") }
        guard let button = PointerButton(rawValue: rawButton) else { throw ProtocolError.invalidValue("pointer button=\(rawButton)") }
        return InputPointerPayload(action: action, button: button, x: try r.u16(), y: try r.u16())
    }
}

/// A two-finger scroll gesture and the momentum the tablet adds after a flick, in the phases
/// macOS uses for trackpad scrolling.
public enum ScrollPhase: UInt8, Sendable {
    case began = 1
    case changed = 2
    case ended = 3
    case momentumBegan = 4
    case momentum = 5
    case momentumEnded = 6
    /// Same as `began`, but scrolls at the Mac's current cursor position (trackpad mode).
    case beganAtCursor = 7
}

/// `dx`/`dy`: how far the fingers moved, in 1/65535 of the video width/height (positive = right /
/// down; content follows the fingers). `x`/`y`: where the fingers are, as in INPUT_POINTER.
public struct InputScrollPayload: Equatable, Sendable {
    public static let size = 9
    public var phase: ScrollPhase
    public var dx: Int16
    public var dy: Int16
    public var x: UInt16
    public var y: UInt16

    public init(phase: ScrollPhase, dx: Int16, dy: Int16, x: UInt16, y: UInt16) {
        self.phase = phase
        self.dx = dx
        self.dy = dy
        self.x = x
        self.y = y
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u8(phase.rawValue)
        w.i16(dx)
        w.i16(dy)
        w.u16(x)
        w.u16(y)
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputScrollPayload {
        var r = ByteReader(data)
        let rawPhase = try r.u8()
        guard let phase = ScrollPhase(rawValue: rawPhase) else { throw ProtocolError.invalidValue("scroll phase=\(rawPhase)") }
        return InputScrollPayload(phase: phase, dx: try r.i16(), dy: try r.i16(), x: try r.u16(), y: try r.u16())
    }
}

public struct InputStatusPayload: Equatable, Sendable {
    public var state: InputState

    public init(state: InputState) { self.state = state }

    public func encode() -> Data { Data([state.rawValue]) }

    public static func decode(_ data: Data) throws -> InputStatusPayload {
        var r = ByteReader(data)
        return InputStatusPayload(state: InputState(wire: try r.u8()))
    }
}

/// Direction the fingers moved across the tablet.
public enum SwipeDirection: UInt8, Sendable {
    case up = 1
    case down = 2
    case left = 3
    case right = 4
}

/// Multi-finger swipe gesture; `x`/`y` locate the gesture on the video frame (0..65535).
public struct InputSwipePayload: Equatable, Sendable {
    public static let size = 6
    public var fingers: UInt8
    public var direction: SwipeDirection
    public var x: UInt16
    public var y: UInt16

    public init(fingers: UInt8, direction: SwipeDirection, x: UInt16, y: UInt16) {
        self.fingers = fingers
        self.direction = direction
        self.x = x
        self.y = y
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u8(fingers)
        w.u8(direction.rawValue)
        w.u16(x)
        w.u16(y)
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputSwipePayload {
        var r = ByteReader(data)
        let fingers = try r.u8()
        let rawDirection = try r.u8()
        guard fingers > 0 else { throw ProtocolError.invalidValue("swipe fingers=\(fingers)") }
        guard let direction = SwipeDirection(rawValue: rawDirection) else {
            throw ProtocolError.invalidValue("swipe direction=\(rawDirection)")
        }
        return InputSwipePayload(fingers: fingers, direction: direction, x: try r.u16(), y: try r.u16())
    }
}

/// Where a tracked three-finger swipe is in its life.
public enum SwipeTrackPhase: UInt8, Sendable {
    case began = 1
    case changed = 2
    /// The fingers lifted: the host decides from travel and speed whether the swipe completes.
    case ended = 3
    /// The touch was taken away (ACTION_CANCEL, touch input stopping): always snap back.
    case cancelled = 4
}

/// The one direction a tracked swipe moves along, fixed when it begins (like the Mac trackpad).
public enum SwipeAxis: UInt8, Sendable {
    /// Spaces left / right.
    case horizontal = 1
    /// Mission Control (up) / App Exposé (down).
    case vertical = 2
}

/// [phase:1][axis:1][travel:i32][velocity:i32][x:2][y:2].
///
/// `travel` is the fingers' movement along the axis since they first touched, in 1/65535 of the
/// video width (horizontal) or height (vertical), positive right / down. `velocity` is their speed
/// along the axis at release, in the same units per second (0 before `ended`). `x`/`y` locate the
/// fingers on the video frame (0..65535).
public struct InputSwipeTrackPayload: Equatable, Sendable {
    public static let size = 14
    public var phase: SwipeTrackPhase
    public var axis: SwipeAxis
    public var travel: Int32
    public var velocity: Int32
    public var x: UInt16
    public var y: UInt16

    public init(phase: SwipeTrackPhase, axis: SwipeAxis, travel: Int32, velocity: Int32 = 0, x: UInt16, y: UInt16) {
        self.phase = phase
        self.axis = axis
        self.travel = travel
        self.velocity = velocity
        self.x = x
        self.y = y
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u8(phase.rawValue)
        w.u8(axis.rawValue)
        w.i32(travel)
        w.i32(velocity)
        w.u16(x)
        w.u16(y)
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputSwipeTrackPayload {
        var r = ByteReader(data)
        let rawPhase = try r.u8(), rawAxis = try r.u8()
        guard let phase = SwipeTrackPhase(rawValue: rawPhase) else { throw ProtocolError.invalidValue("swipe phase=\(rawPhase)") }
        guard let axis = SwipeAxis(rawValue: rawAxis) else { throw ProtocolError.invalidValue("swipe axis=\(rawAxis)") }
        return InputSwipeTrackPayload(
            phase: phase, axis: axis, travel: try r.i32(), velocity: try r.i32(), x: try r.u16(), y: try r.u16())
    }
}

/// [features:1]. Unknown bits are ignored, so later hosts can add features.
public struct InputFeaturesPayload: Equatable, Sendable {
    public static let size = 1
    public var features: HostInputFeatures

    public init(features: HostInputFeatures) { self.features = features }

    public func encode() -> Data { Data([features.rawValue]) }

    public static func decode(_ data: Data) throws -> InputFeaturesPayload {
        var r = ByteReader(data)
        return InputFeaturesPayload(features: HostInputFeatures(rawValue: try r.u8()))
    }
}

/// Relative finger travel for trackpad mode, in 1/65535 of the video width/height (signed).
public struct InputMoveRelPayload: Equatable, Sendable {
    public static let size = 4
    public var dx: Int16
    public var dy: Int16

    public init(dx: Int16, dy: Int16) {
        self.dx = dx
        self.dy = dy
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.i16(dx)
        w.i16(dy)
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputMoveRelPayload {
        var r = ByteReader(data)
        return InputMoveRelPayload(dx: try r.i16(), dy: try r.i16())
    }
}

/// Staged UTF-8 text sent from the tablet's virtual keyboard bar.
public struct InputTextPayload: Equatable, Sendable {
    public static let maxBytes = 4_096
    public static let flagSubmitEnter: UInt8 = 1

    public var text: String
    public var submitEnter: Bool

    public init(text: String, submitEnter: Bool = false) {
        self.text = text
        self.submitEnter = submitEnter
    }

    public func encode() -> Data {
        let utf8 = Data(text.utf8.prefix(Self.maxBytes))
        var w = ByteWriter(capacity: 3 + utf8.count)
        w.u8(submitEnter ? Self.flagSubmitEnter : 0)
        w.u16(UInt16(utf8.count))
        w.bytes(utf8)
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputTextPayload {
        var r = ByteReader(data)
        let flags = try r.u8()
        let length = Int(try r.u16())
        guard length <= maxBytes else { throw ProtocolError.payloadTooLarge(length) }
        let raw = try r.bytes(length)
        guard let text = String(data: raw, encoding: .utf8) else {
            throw ProtocolError.invalidValue("invalid utf8 text")
        }
        return InputTextPayload(text: text, submitEnter: (flags & flagSubmitEnter) != 0)
    }
}

public enum SpecialKey: UInt8, Sendable {
    case returnKey = 1
    case backspace = 2
    case tab = 3
    case escape = 4

    public var macKeyCode: UInt16 {
        switch self {
        case .returnKey: return 36
        case .backspace: return 51
        case .tab: return 48
        case .escape: return 53
        }
    }

    public var label: String {
        switch self {
        case .returnKey: return "Return"
        case .backspace: return "Backspace"
        case .tab: return "Tab"
        case .escape: return "Escape"
        }
    }
}

public struct InputKeyPayload: Equatable, Sendable {
    public static let size = 1
    public var key: SpecialKey

    public init(key: SpecialKey) { self.key = key }

    public func encode() -> Data { Data([key.rawValue]) }

    public static func decode(_ data: Data) throws -> InputKeyPayload {
        var r = ByteReader(data)
        let raw = try r.u8()
        guard let key = SpecialKey(rawValue: raw) else {
            throw ProtocolError.invalidValue("special key=\(raw)")
        }
        return InputKeyPayload(key: key)
    }
}

/// Modifier keys held with a physical key (`InputHardwareKeyPayload.modifiers`).
public struct HardwareKeyModifiers: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = HardwareKeyModifiers(rawValue: 1 << 0)
    public static let control = HardwareKeyModifiers(rawValue: 1 << 1)
    public static let option = HardwareKeyModifiers(rawValue: 1 << 2)
    public static let command = HardwareKeyModifiers(rawValue: 1 << 3)
    public static let capsLock = HardwareKeyModifiers(rawValue: 1 << 4)
    public static let function = HardwareKeyModifiers(rawValue: 1 << 5)
}

/// One key of a physical keyboard attached to the tablet, already translated to a macOS virtual
/// key code (kVK_*): [flags:1][keyCode:u16][modifiers:1]. flags bit 0 = pressed (else released),
/// bit 1 = auto-repeat of a held key.
public struct InputHardwareKeyPayload: Equatable, Sendable {
    public static let size = 4
    public static let flagDown: UInt8 = 1 << 0
    public static let flagRepeat: UInt8 = 1 << 1
    /// kVK_UpArrow is 126; nothing on a Mac keyboard goes past 127.
    public static let maxKeyCode: UInt16 = 127

    public var down: Bool
    public var isRepeat: Bool
    public var keyCode: UInt16
    public var modifiers: HardwareKeyModifiers

    public init(down: Bool, isRepeat: Bool = false, keyCode: UInt16, modifiers: HardwareKeyModifiers = []) {
        self.down = down
        self.isRepeat = isRepeat
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u8((down ? Self.flagDown : 0) | (isRepeat ? Self.flagRepeat : 0))
        w.u16(keyCode)
        w.u8(modifiers.rawValue)
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputHardwareKeyPayload {
        var r = ByteReader(data)
        let flags = try r.u8()
        let keyCode = try r.u16()
        let modifiers = HardwareKeyModifiers(rawValue: try r.u8())
        guard keyCode <= maxKeyCode else { throw ProtocolError.invalidValue("hardware key=\(keyCode)") }
        return InputHardwareKeyPayload(
            down: flags & flagDown != 0, isRepeat: flags & flagRepeat != 0, keyCode: keyCode, modifiers: modifiers)
    }

    /// kVK codes of the modifier keys themselves: they post as flagsChanged, not keyDown / keyUp.
    public var isModifierKey: Bool { Self.modifierKeyCodes.contains(keyCode) }

    /// Command 55 / 54, Shift 56 / 60, Caps Lock 57, Option 58 / 61, Control 59 / 62, Function 63.
    public static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    /// Arrows and the navigation block carry Fn (and arrows the numeric-pad flag) on a real Mac keyboard.
    public static let arrowKeyCodes: Set<UInt16> = [123, 124, 125, 126]
    public static let functionFlagKeyCodes: Set<UInt16> = [114, 115, 116, 117, 119, 121, 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    /// Keys whose name is safe to log: they type no character.
    public var isCharacterKey: Bool {
        switch keyCode {
        case 36, 48, 51, 53, 76, 71: return false   // Return, Tab, Backspace, Escape, keypad Enter, Clear
        case 96...127: return false                  // F-keys, navigation block, arrows
        default: return !isModifierKey
        }
    }
}

/// Buttons held on a physical mouse (`InputMouseRelPayload.buttons`).
public struct MouseButtons: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let left = MouseButtons(rawValue: 1 << 0)
    public static let right = MouseButtons(rawValue: 1 << 1)
    public static let middle = MouseButtons(rawValue: 1 << 2)
    public static let back = MouseButtons(rawValue: 1 << 3)
    public static let forward = MouseButtons(rawValue: 1 << 4)

    /// In the order they are pressed and released when several change in one report.
    public static let all: [MouseButtons] = [.left, .right, .middle, .back, .forward]
}

/// One report of a physical mouse read raw from the tablet's kernel:
/// [dx:i16][dy:i16][buttons:u8][wheelV:i8][wheelH:i8]. dx / dy are mouse counts (positive =
/// right / down), buttons the full held state after this report, wheelV notches away from the
/// user positive, wheelH notches to the right positive.
public struct InputMouseRelPayload: Equatable, Sendable {
    public static let size = 7

    public var dx: Int16
    public var dy: Int16
    public var buttons: MouseButtons
    public var wheelV: Int8
    public var wheelH: Int8

    public init(dx: Int16 = 0, dy: Int16 = 0, buttons: MouseButtons = [], wheelV: Int8 = 0, wheelH: Int8 = 0) {
        self.dx = dx
        self.dy = dy
        self.buttons = buttons
        self.wheelV = wheelV
        self.wheelH = wheelH
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.i16(dx)
        w.i16(dy)
        w.u8(buttons.rawValue)
        w.u8(UInt8(bitPattern: wheelV))
        w.u8(UInt8(bitPattern: wheelH))
        return w.data
    }

    public static func decode(_ data: Data) throws -> InputMouseRelPayload {
        var r = ByteReader(data)
        return InputMouseRelPayload(
            dx: try r.i16(), dy: try r.i16(), buttons: MouseButtons(rawValue: try r.u8()),
            wheelV: Int8(bitPattern: try r.u8()), wheelH: Int8(bitPattern: try r.u8()))
    }
}

/// Pointer acceleration for a raw mouse: slow hand movements stay precise, fast ones cross the
/// screen. Pure so it is unit-tested; the host applies it to every report.
public enum MouseAcceleration {
    /// macOS' default "Tracking speed" for mice (`com.apple.mouse.scaling`).
    public static let defaultScaling = 0.6875
    /// Speed (counts per report) past which the gain stops growing.
    public static let speedCap = 40.0

    /// Points per count when the hand barely moves (a ~1000 dpi mouse at ~80 reports a second).
    public static let baseGain = 0.6

    /// Points to move for one report of (dx, dy) counts. `scaling` 0…3 like System Settings;
    /// at 0 the mouse moves `baseGain` points per count, unaccelerated. Measured 2026-12-25 on a
    /// BT5.1 mouse: with a gain growing to ~4.4 the cursor crossed 1280 pt in under half a
    /// second; this curve tops out near 1.6 pt per count at macOS' default tracking speed.
    public static func points(dx: Int16, dy: Int16, scaling: Double = defaultScaling) -> (dx: Double, dy: Double) {
        let speed = hypot(Double(dx), Double(dy))
        guard speed > 0 else { return (0, 0) }
        let s = max(0, min(scaling, 3))
        let gain = baseGain * (1 + s * min(speed, speedCap) / 16)
        return (Double(dx) * gain, Double(dy) * gain)
    }

    /// Scroll lines for wheel notches; natural scrolling flips the direction like on a real mouse
    /// (synthesized events are not flipped by macOS). Returned as (vertical, horizontal) for
    /// CGEvent's wheel1 / wheel2: positive vertical scrolls up, positive horizontal scrolls left.
    public static func wheelLines(wheelV: Int8, wheelH: Int8, natural: Bool) -> (v: Int32, h: Int32) {
        let v = Int32(wheelV) * 3
        let h = -Int32(wheelH) * 3
        return natural ? (-v, -h) : (v, h)
    }
}

public enum TextSegment: Equatable, Sendable {
    case text(String)
    case returnKey
}

/// Pure geometry for touch input (unit-tested; the CGEvent side lives in the host).
public enum InputMapping {
    public static let fullScale = 65_535.0
    public static let defaultTrackpadScale = 1.25

    /// A normalized position on a display's bounds (global points), kept inside the display so
    /// the pointer never lands on a neighbouring one.
    public static func point(x: UInt16, y: UInt16, in bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(bounds.minX + Double(x) / fullScale * bounds.width, bounds.maxX - 1),
            y: min(bounds.minY + Double(y) / fullScale * bounds.height, bounds.maxY - 1))
    }

    /// Normalized finger movement in points on a display of `size`.
    public static func distance(dx: Int16, dy: Int16, in size: CGSize) -> (dx: Double, dy: Double) {
        (Double(dx) / fullScale * size.width, Double(dy) / fullScale * size.height)
    }

    /// Applies relative trackpad movement to `current`, clamping to the nearest rect in `displayBounds`
    /// so the cursor can travel freely across connected displays without leaving the visible desktop.
    public static func relativePoint(
        from current: CGPoint, dx: Int16, dy: Int16, in size: CGSize,
        scale: Double = defaultTrackpadScale, displayBounds: [CGRect]
    ) -> CGPoint {
        let delta = distance(dx: dx, dy: dy, in: size)
        let candidate = CGPoint(x: current.x + delta.dx * scale, y: current.y + delta.dy * scale)
        return clamp(candidate, to: displayBounds)
    }

    /// `candidate` if it lies on a display, else the nearest point of the nearest display.
    public static func clamp(_ candidate: CGPoint, to displayBounds: [CGRect]) -> CGPoint {
        guard !displayBounds.isEmpty else { return candidate }
        if displayBounds.contains(where: { $0.contains(candidate) }) { return candidate }
        var best = candidate
        var bestDist = Double.infinity
        for rect in displayBounds {
            guard !rect.isEmpty else { continue }
            let clamped = CGPoint(
                x: min(max(candidate.x, rect.minX), rect.maxX - 1),
                y: min(max(candidate.y, rect.minY), rect.maxY - 1))
            let dist = hypot(candidate.x - clamped.x, candidate.y - clamped.y)
            if dist < bestDist {
                bestDist = dist
                best = clamped
            }
        }
        return best
    }

    /// Standard macOS trackpad three-finger swipe shortcuts (Ctrl + Arrow):
    /// up = Mission Control, down = App Exposé, left = Space right, right = Space left.
    public static func swipeShortcut(for direction: SwipeDirection) -> (keyCode: UInt16, label: String) {
        switch direction {
        case .up: return (126, "Mission Control (Ctrl+↑)")
        case .down: return (125, "App Exposé (Ctrl+↓)")
        case .left: return (124, "Space to the right (Ctrl+→)")
        case .right: return (123, "Space to the left (Ctrl+←)")
        }
    }

    /// Splits arbitrary text into Return keys and Unicode chunks of at most `maxUtf16Units`
    /// without breaking UTF-16 surrogate pairs (e.g. emoji), matching CGEvent's safe limit.
    public static func splitTextSegments(_ input: String, maxUtf16Units: Int = 16) -> [TextSegment] {
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var result = [TextSegment]()
        for (lineIndex, line) in lines.enumerated() {
            if lineIndex > 0 { result.append(.returnKey) }
            if line.isEmpty { continue }
            var current = ""
            var units = 0
            for ch in line {
                let chUnits = ch.utf16.count
                if units > 0 && units + chUnits > maxUtf16Units {
                    result.append(.text(current))
                    current = ""
                    units = 0
                }
                current.append(ch)
                units += chUnits
            }
            if !current.isEmpty { result.append(.text(current)) }
        }
        return result
    }

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
    ]
    private static let editableSubroles: Set<String> = [
        "AXSearchField", "AXSecureTextField",
    ]

    /// Pure classification for the focused macOS accessibility element after a tablet click.
    public static func isEditableAccessibilityElement(
        role: String?, subrole: String?, enabled: Bool = true, hasEditableAncestor: Bool = false
    ) -> Bool {
        guard enabled else { return false }
        if let role, editableRoles.contains(role) { return true }
        if let subrole, editableSubroles.contains(subrole) { return true }
        return hasEditableAncestor
    }
}

/// macOS counts multi-clicks itself only for real hardware; synthesized events carry the count.
/// A press is part of a double/triple click when it follows the previous press of the same button
/// within the system's double-click interval and lands close to it (fingers are not precise).
public struct ClickCounter {
    public static let maxDistance = 24.0  // points
    public private(set) var count = 0
    private var lastDownAt = -Double.infinity
    private var lastPoint = CGPoint.zero
    private var lastButton: PointerButton?

    public init() {}

    public mutating func press(_ button: PointerButton, at point: CGPoint, now: Double, interval: Double) -> Int {
        let close = hypot(point.x - lastPoint.x, point.y - lastPoint.y) <= Self.maxDistance
        count = button == lastButton && now - lastDownAt <= interval && close ? min(count + 1, 3) : 1
        lastDownAt = now
        lastPoint = point
        lastButton = button
        return count
    }

    public mutating func reset() {
        count = 0
        lastDownAt = -Double.infinity
        lastPoint = .zero
        lastButton = nil
    }
}

public struct VideoFlags: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let keyframe = VideoFlags(rawValue: 1 << 0)
    public static let endOfFrame = VideoFlags(rawValue: 1 << 1)
}

/// Prefix of a TCP_VIDEO_FRAME payload; the Annex-B frame follows it.
public struct TcpVideoFrameHeader: Equatable {
    public static let size = 13
    public var frameSeq: UInt32
    public var flags: VideoFlags
    public var ptsUs: UInt64

    public init(frameSeq: UInt32, flags: VideoFlags, ptsUs: UInt64) {
        self.frameSeq = frameSeq
        self.flags = flags
        self.ptsUs = ptsUs
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u32(frameSeq)
        w.u8(flags.rawValue)
        w.u64(ptsUs)
        return w.data
    }

    public static func decode(_ data: Data) throws -> (TcpVideoFrameHeader, Data) {
        var r = ByteReader(data)
        let header = TcpVideoFrameHeader(frameSeq: try r.u32(), flags: VideoFlags(rawValue: try r.u8()), ptsUs: try r.u64())
        return (header, r.rest())
    }
}

// MARK: - UDP video datagrams

/// 28-byte header: magic "TV", version, flags, sessionId, frameSeq, fragIdx, fragCount, ptsUs.
public struct UdpVideoHeader: Equatable {
    public var flags: VideoFlags
    public var sessionId: UInt64
    public var frameSeq: UInt32
    public var fragIdx: UInt16
    public var fragCount: UInt16
    public var ptsUs: UInt64

    public init(flags: VideoFlags, sessionId: UInt64, frameSeq: UInt32, fragIdx: UInt16, fragCount: UInt16, ptsUs: UInt64) {
        self.flags = flags
        self.sessionId = sessionId
        self.frameSeq = frameSeq
        self.fragIdx = fragIdx
        self.fragCount = fragCount
        self.ptsUs = ptsUs
    }

    public func encode(into data: inout Data) {
        var w = ByteWriter(capacity: ProtocolConstants.udpHeaderSize)
        w.bytes(ProtocolConstants.udpMagic)
        w.u8(ProtocolConstants.version)
        w.u8(flags.rawValue)
        w.u64(sessionId)
        w.u32(frameSeq)
        w.u16(fragIdx)
        w.u16(fragCount)
        w.u64(ptsUs)
        data.append(w.data)
    }

    /// Returns nil for anything malformed: wrong magic/version, fragCount 0 or above the limit,
    /// fragIdx out of range, or a datagram larger than the protocol allows.
    public static func decode(from datagram: Data) -> UdpVideoHeader? {
        guard datagram.count >= ProtocolConstants.udpHeaderSize,
              datagram.count <= ProtocolConstants.maxUdpDatagram else { return nil }
        var r = ByteReader(datagram)
        guard let m0 = try? r.u8(), let m1 = try? r.u8(), m0 == ProtocolConstants.udpMagic[0], m1 == ProtocolConstants.udpMagic[1],
              let version = try? r.u8(), version == ProtocolConstants.version,
              let flags = try? r.u8(), let sessionId = try? r.u64(), let frameSeq = try? r.u32(),
              let fragIdx = try? r.u16(), let fragCount = try? r.u16(), let ptsUs = try? r.u64()
        else { return nil }
        guard fragCount > 0, Int(fragCount) <= ProtocolConstants.maxFragments, fragIdx < fragCount else { return nil }
        return UdpVideoHeader(
            flags: VideoFlags(rawValue: flags), sessionId: sessionId, frameSeq: frameSeq,
            fragIdx: fragIdx, fragCount: fragCount, ptsUs: ptsUs)
    }
}

public enum PacketFragmenter {
    /// Splits one Annex-B frame into datagrams of at most 1200 bytes. Every fragment except the
    /// last carries exactly `maxUdpPayload` bytes, which lets the client place fragments by index
    /// into a pre-allocated buffer. Returns [] for empty frames or frames above `maxFrameBytes`.
    public static func fragment(frameData: Data, sessionId: UInt64, frameSeq: UInt32, ptsUs: UInt64, isKeyframe: Bool) -> [Data] {
        let chunk = ProtocolConstants.maxUdpPayload
        guard !frameData.isEmpty, frameData.count <= ProtocolConstants.maxFrameBytes else { return [] }
        let count = (frameData.count + chunk - 1) / chunk
        var packets = [Data]()
        packets.reserveCapacity(count)
        var offset = frameData.startIndex
        for index in 0..<count {
            let end = min(offset + chunk, frameData.endIndex)
            var flags: VideoFlags = isKeyframe ? [.keyframe] : []
            if index == count - 1 { flags.insert(.endOfFrame) }
            var packet = Data()
            packet.reserveCapacity(ProtocolConstants.udpHeaderSize + (end - offset))
            UdpVideoHeader(
                flags: flags, sessionId: sessionId, frameSeq: frameSeq,
                fragIdx: UInt16(index), fragCount: UInt16(count), ptsUs: ptsUs
            ).encode(into: &packet)
            packet.append(frameData[offset..<end])
            packets.append(packet)
            offset = end
        }
        return packets
    }
}

// MARK: - Pairing

public enum PairingCrypto {
    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    private static func randomUInt32() -> UInt32 {
        randomBytes(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    /// Uniform 000000–999999 (rejection sampling removes modulo bias).
    public static func generatePin6() -> String {
        let limit = UInt32.max - (UInt32.max % 1_000_000)
        var value = randomUInt32()
        while value >= limit { value = randomUInt32() }
        return String(format: "%06u", value % 1_000_000)
    }

    public static func isValidPin(_ pin: String) -> Bool {
        pin.utf8.count == 6 && pin.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// Accepts either a 6-digit ASCII LAN PIN or a passphrase (>= 12 chars, <= 128 UTF-8 bytes, no control chars).
    public static func isValidSecret(_ secret: String) -> Bool {
        if isValidPin(secret) { return true }
        guard secret.count >= 12 else { return false }
        let bytes = Array(secret.utf8)
        guard bytes.count <= 128 else { return false }
        return !bytes.contains { $0 < 0x20 || $0 == 0x7F }
    }

    public static func generateNonce32() -> Data { randomBytes(32) }

    public static func generateSessionId() -> UInt64 {
        while true {
            let id = randomBytes(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if id != 0 { return id }
        }
    }

    /// HMAC-SHA256(key = UTF8(pin), message = nonce || "revdesk-v1").
    public static func computeProof(pin: String, nonce: Data) -> Data {
        var message = nonce
        message.append(ProtocolConstants.authMessageSuffix)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(pin.utf8)))
        return Data(mac)
    }

    /// Constant-time comparison so response timing reveals nothing about the expected proof.
    public static func verifyProof(pin: String, nonce: Data, proof: Data) -> Bool {
        let expected = [UInt8](computeProof(pin: pin, nonce: nonce))
        let given = [UInt8](proof)
        guard given.count == expected.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<expected.count { diff |= expected[i] ^ given[i] }
        return diff == 0
    }
}

/// A single reachable endpoint advertised by the host after authentication (`hostRoutes`).
public struct HostRoute: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        case lan = 0
        case remote = 1
        case wss = 2
        case usb = 3
    }

    public let kind: Kind
    public let host: String
    public let port: UInt16

    public init(kind: Kind, host: String, port: UInt16) {
        self.kind = kind
        self.host = AddressClassifier.normalizeHost(host)
        self.port = port
    }
}

/// `[count:u8]` followed by `count` entries of `[kind:u8][port:u16][hostLen:u16][host UTF-8]`.
public struct HostRoutesPayload: Equatable, Sendable {
    public static let maxRoutes = 16
    public static let maxHostBytes = 512

    public let routes: [HostRoute]

    public init(routes: [HostRoute]) {
        self.routes = Array(routes.prefix(Self.maxRoutes))
    }

    public func encode() -> Data {
        var valid: [(HostRoute, Data)] = []
        for route in routes {
            let host = AddressClassifier.normalizeHost(route.host)
            guard !host.isEmpty, route.port >= 1,
                  !host.contains("\r"), !host.contains("\n")
            else { continue }
            if route.kind == .wss {
                guard let endpoint = TunnelConfig.parseTunnelUrl(host), endpoint.secure else { continue }
            } else if route.kind == .usb {
                guard AddressClassifier.isLoopbackHost(host) else { continue }
            }
            let hostData = Data(host.utf8)
            guard hostData.count <= Self.maxHostBytes else { continue }
            valid.append((HostRoute(kind: route.kind, host: host, port: route.port), hostData))
            if valid.count >= Self.maxRoutes { break }
        }
        var w = ByteWriter(capacity: valid.count * 16 + 1)
        w.u8(UInt8(valid.count))
        for (route, hostData) in valid {
            w.u8(route.kind.rawValue)
            w.u16(route.port)
            w.u16(UInt16(hostData.count))
            w.bytes(hostData)
        }
        return w.data
    }

    public static func decode(_ data: Data) throws -> HostRoutesPayload {
        var r = ByteReader(data)
        let count = Int(try r.u8())
        guard count <= maxRoutes else { throw ProtocolError.invalidValue("hostRoutes count=\(count)") }
        var out: [HostRoute] = []
        for _ in 0..<count {
            let rawKind = try r.u8()
            guard let kind = HostRoute.Kind(rawValue: rawKind) else {
                throw ProtocolError.invalidValue("hostRoutes kind=\(rawKind)")
            }
            let port = try r.u16()
            let hostLen = Int(try r.u16())
            guard port >= 1, hostLen >= 1, hostLen <= maxHostBytes else {
                throw ProtocolError.invalidValue("hostRoutes entry")
            }
            let hostBytes = try r.bytes(hostLen)
            guard let rawHost = String(data: hostBytes, encoding: .utf8) else {
                throw ProtocolError.invalidValue("hostRoutes utf8")
            }
            let host = AddressClassifier.normalizeHost(rawHost)
            guard !host.isEmpty, !host.contains("\r"), !host.contains("\n") else {
                throw ProtocolError.invalidValue("hostRoutes host")
            }
            if kind == .wss {
                guard let endpoint = TunnelConfig.parseTunnelUrl(host), endpoint.secure else {
                    throw ProtocolError.invalidValue("hostRoutes wss")
                }
            } else if kind == .usb {
                guard AddressClassifier.isLoopbackHost(host) else {
                    throw ProtocolError.invalidValue("hostRoutes usb")
                }
            }
            out.append(HostRoute(kind: kind, host: host, port: port))
        }
        return HostRoutesPayload(routes: out)
    }
}

/// 5 failed proofs from one IP within 60 s lock that IP out for 30 s.
/// Not thread-safe: use it from the control server's queue only.
public final class AuthRateLimiter {
    public let maxFailures: Int
    public let windowMs: UInt64
    public let cooldownMs: UInt64
    private var failures: [String: [UInt64]] = [:]
    private var blockedUntil: [String: UInt64] = [:]

    public init(maxFailures: Int = 5, windowMs: UInt64 = 60_000, cooldownMs: UInt64 = 30_000) {
        self.maxFailures = maxFailures
        self.windowMs = windowMs
        self.cooldownMs = cooldownMs
    }

    public func isBlocked(ip: String, nowMs: UInt64) -> Bool {
        guard let until = blockedUntil[ip] else { return false }
        if nowMs < until { return true }
        blockedUntil[ip] = nil
        return false
    }

    public func recordFailure(ip: String, nowMs: UInt64) {
        prune(nowMs: nowMs)
        var recent = (failures[ip] ?? []).filter { Self.age($0, now: nowMs) < windowMs }
        recent.append(nowMs)
        if recent.count >= maxFailures {
            blockedUntil[ip] = nowMs + cooldownMs
            failures[ip] = nil
        } else {
            failures[ip] = recent
        }
    }

    public func recordSuccess(ip: String) {
        failures[ip] = nil
        blockedUntil[ip] = nil
    }

    /// Saturating age so a timestamp from the "future" can never underflow and trap.
    private static func age(_ time: UInt64, now: UInt64) -> UInt64 { now > time ? now - time : 0 }

    /// Bounds memory: forget IPs whose last failure is outside the window.
    private func prune(nowMs: UInt64) {
        failures = failures.filter { _, times in times.contains { Self.age($0, now: nowMs) < windowMs } }
        blockedUntil = blockedUntil.filter { _, until in until > nowMs }
    }
}

/// Lets at most one forced keyframe through per `minIntervalNs` (150 ms by default).
public final class IdrThrottle {
    public let minIntervalNs: UInt64
    private var lastAllowedNs: UInt64?

    public init(minIntervalNs: UInt64 = ProtocolConstants.minIdrIntervalNs) {
        self.minIntervalNs = minIntervalNs
    }

    public func shouldAllow(nowNs: UInt64) -> Bool {
        if let last = lastAllowedNs, nowNs >= last, nowNs - last < minIntervalNs { return false }
        lastAllowedNs = nowNs
        return true
    }

    public func reset() { lastAllowedNs = nil }
}
