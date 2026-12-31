import Foundation
import RevDeskCore

/// Rebuilds H.264 frames from UDP fragments (port of the Android client's `FrameReassembler`).
///
/// One pre-allocated frame buffer and one received-flag array are reused for every frame. Fragments
/// of the current frame may arrive in any order. Low latency beats completeness: as soon as a newer
/// frame starts while the current one is incomplete (or no fragment arrives for
/// `inactivityTimeoutNs`), the current frame is dropped, `needsIdr` turns on and every P-frame is
/// ignored until a whole keyframe arrives.
///
/// Not thread-safe: use it from the receiver thread only.
public final class FrameReassembler {
    public enum Result: Equatable, Sendable {
        case none
        case frameReady
        case gapDetected
        case invalid
        case stale
        case ignoredAwaitingKeyframe
        case wrongSession
    }

    /// An incomplete frame that has received nothing for this long is given up.
    public static let inactivityTimeoutNs: UInt64 = 60_000_000

    private enum State { case assembling, completed, dropped, ignored }

    private let maxFrameBytes: Int
    private let maxFragments: Int
    private let frame: UnsafeMutableRawBufferPointer
    private var received: [Bool]

    private var haveNewest = false
    private var newestSeq: UInt32 = 0
    private var newestState: State = .completed

    private var fragCount = 0
    private var fragsReceived = 0
    private var frameLength = 0
    private var keyframe = false
    private var ptsUs: UInt64 = 0
    private var lastPacketNs: UInt64 = 0

    public private(set) var lastCompletedSeq: Int64 = -1
    public private(set) var isAwaitingKeyframe = true
    public private(set) var needsIdr = false

    public private(set) var readyLength = 0
    public private(set) var readySeq: UInt32 = 0
    public private(set) var readyPtsUs: UInt64 = 0
    public private(set) var readyKeyframe = false

    public private(set) var framesCompleted = 0
    public private(set) var gapCount = 0
    public private(set) var invalidCount = 0
    public private(set) var staleCount = 0
    public private(set) var ignoredCount = 0
    public private(set) var wrongSessionCount = 0

    public init(maxFrameBytes: Int = ProtocolConstants.maxFrameBytes, maxFragments: Int = ProtocolConstants.maxFragments) {
        precondition(maxFrameBytes > 0 && maxFragments > 0 && maxFragments <= ProtocolConstants.maxFragments, "bad limits")
        self.maxFrameBytes = maxFrameBytes
        self.maxFragments = maxFragments
        frame = UnsafeMutableRawBufferPointer.allocate(byteCount: maxFrameBytes, alignment: 16)
        received = [Bool](repeating: false, count: maxFragments)
    }

    deinit { frame.deallocate() }

    /// The frame returned by the last `.frameReady`, valid until the next `feed`.
    public var readyFrame: UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(frame)[0..<readyLength])
    }

    /// A copy of the ready frame.
    public func readyFrameData() -> Data { Data(readyFrame) }

    public func feed(_ datagram: Data, expectedSessionId: UInt64, nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Result {
        datagram.withUnsafeBytes { feed($0, expectedSessionId: expectedSessionId, nowNs: nowNs) }
    }

    /// Consumes one datagram. On `.frameReady` the frame is in `readyFrame`.
    public func feed(_ datagram: UnsafeRawBufferPointer, expectedSessionId: UInt64, nowNs: UInt64) -> Result {
        guard let header = Self.parseHeader(datagram), Int(header.fragCount) <= maxFragments else { return invalid() }
        let payloadLength = datagram.count - ProtocolConstants.udpHeaderSize
        let last = header.fragIdx == header.fragCount - 1
        // Every fragment but the last is exactly full, which is what lets us place by index.
        if last ? payloadLength < 1 : payloadLength != ProtocolConstants.maxUdpPayload { return invalid() }
        let offset = Int(header.fragIdx) * ProtocolConstants.maxUdpPayload
        if offset + payloadLength > maxFrameBytes { return invalid() }
        if header.sessionId != expectedSessionId {
            wrongSessionCount += 1
            return .wrongSession
        }

        var gap = false
        if haveNewest {
            let age = Self.seqDiff(header.frameSeq, newestSeq)
            if age < 0 { return stale() }
            if age == 0 {
                if newestState == .ignored { return ignored() }
                if newestState != .assembling { return stale() }
                if Int(header.fragCount) != fragCount || header.keyframe != keyframe { return invalid() }
            } else {
                if newestState == .assembling {
                    dropCurrent()
                    gap = true
                } else if !isAwaitingKeyframe, lastCompletedSeq >= 0,
                          Self.seqDiff(header.frameSeq, UInt32(truncatingIfNeeded: lastCompletedSeq)) > 1 {
                    markGap()  // a whole frame never arrived
                    gap = true
                }
                if !beginFrame(header, nowNs: nowNs) { return gap ? .gapDetected : ignored() }
            }
        } else if !beginFrame(header, nowNs: nowNs) {
            return ignored()
        }

        let index = Int(header.fragIdx)
        if received[index] { return gap ? .gapDetected : .none }  // duplicate
        let source = UnsafeRawBufferPointer(rebasing: datagram[ProtocolConstants.udpHeaderSize...])
        UnsafeMutableRawBufferPointer(rebasing: frame[offset..<(offset + payloadLength)]).copyMemory(from: source)
        received[index] = true
        fragsReceived += 1
        lastPacketNs = nowNs
        if last { frameLength = offset + payloadLength }
        if fragsReceived < fragCount { return gap ? .gapDetected : .none }

        newestState = .completed
        lastCompletedSeq = Int64(newestSeq)
        if keyframe {
            isAwaitingKeyframe = false
            needsIdr = false
        }
        readyLength = frameLength
        readySeq = newestSeq
        readyPtsUs = ptsUs
        readyKeyframe = keyframe
        framesCompleted += 1
        return .frameReady
    }

    /// Call periodically. Returns true if an incomplete frame was dropped because no fragment
    /// arrived for `inactivityTimeoutNs`.
    @discardableResult
    public func checkTimeout(nowNs: UInt64) -> Bool {
        guard haveNewest, newestState == .assembling, nowNs > lastPacketNs,
              nowNs - lastPacketNs > Self.inactivityTimeoutNs else { return false }
        dropCurrent()
        return true
    }

    /// Forget everything (new session): the next frame must be a keyframe.
    public func reset() {
        haveNewest = false
        newestState = .completed
        lastCompletedSeq = -1
        isAwaitingKeyframe = true
        needsIdr = false
    }

    public func clearNeedsIdr() { needsIdr = false }

    /// Signed distance between two 32-bit frame sequence numbers (serial number arithmetic).
    public static func seqDiff(_ a: UInt32, _ b: UInt32) -> Int32 { Int32(bitPattern: a &- b) }

    // MARK: - Private

    struct Header {
        var keyframe: Bool
        var sessionId: UInt64
        var frameSeq: UInt32
        var fragIdx: UInt16
        var fragCount: UInt16
        var ptsUs: UInt64
    }

    /// Same checks as `UdpVideoHeader.decode`, without allocating.
    static func parseHeader(_ d: UnsafeRawBufferPointer) -> Header? {
        guard d.count >= ProtocolConstants.udpHeaderSize, d.count <= ProtocolConstants.maxUdpDatagram,
              d[0] == ProtocolConstants.udpMagic[0], d[1] == ProtocolConstants.udpMagic[1],
              d[2] == ProtocolConstants.version else { return nil }
        func u16(_ o: Int) -> UInt16 { UInt16(d[o]) << 8 | UInt16(d[o + 1]) }
        func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) << 16 | UInt32(u16(o + 2)) }
        func u64(_ o: Int) -> UInt64 { UInt64(u32(o)) << 32 | UInt64(u32(o + 4)) }
        let flags = VideoFlags(rawValue: d[3])
        let fragIdx = u16(16), fragCount = u16(18)
        guard fragCount > 0, Int(fragCount) <= ProtocolConstants.maxFragments, fragIdx < fragCount else { return nil }
        return Header(keyframe: flags.contains(.keyframe), sessionId: u64(4), frameSeq: u32(12),
                      fragIdx: fragIdx, fragCount: fragCount, ptsUs: u64(20))
    }

    private func beginFrame(_ h: Header, nowNs: UInt64) -> Bool {
        haveNewest = true
        newestSeq = h.frameSeq
        if isAwaitingKeyframe && !h.keyframe {
            newestState = .ignored
            return false
        }
        newestState = .assembling
        fragCount = Int(h.fragCount)
        fragsReceived = 0
        frameLength = -1
        keyframe = h.keyframe
        ptsUs = h.ptsUs
        lastPacketNs = nowNs
        for i in 0..<fragCount { received[i] = false }
        return true
    }

    private func dropCurrent() {
        newestState = .dropped
        markGap()
    }

    private func markGap() {
        gapCount += 1
        isAwaitingKeyframe = true
        needsIdr = true
    }

    private func invalid() -> Result {
        invalidCount += 1
        return .invalid
    }

    private func stale() -> Result {
        staleCount += 1
        return .stale
    }

    private func ignored() -> Result {
        ignoredCount += 1
        return .ignoredAwaitingKeyframe
    }
}
