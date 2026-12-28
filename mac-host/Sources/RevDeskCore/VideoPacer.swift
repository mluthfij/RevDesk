import Foundation

/// Paces TCP video by what the tablet has received (`videoAck`), not by what the Mac's socket
/// accepted.
///
/// A socket reports a send as done once the bytes sit in a local buffer: the kernel's own, or
/// `cloudflared`'s, which drains the loopback link at once and holds everything for the slower
/// trip through Cloudflare. Pacing on that lets seconds of video queue up between Mac and tablet.
/// Counting only frames the tablet acknowledged keeps the queue to about one round trip; when the
/// link slows down, the host encodes fewer frames instead of queueing them.
public struct VideoPacer: Sendable {
    /// No new frame is encoded while this much video is unacknowledged.
    public static let softCapBytes = 192 * 1_024
    /// An already encoded frame is dropped (costing a keyframe) only past this much.
    public static let hardCapBytes = 1_024 * 1_024
    /// The oldest unacknowledged frame may be this much older than the fastest round trip seen...
    public static let queueSlackNs: UInt64 = 100_000_000
    /// ...but the limit is never below this, so a fast LAN still has room for a few frames.
    public static let minQueueAgeNs: UInt64 = 150_000_000
    /// Before the first acknowledgement measures the round trip.
    public static let defaultQueueAgeNs: UInt64 = 300_000_000
    /// The fastest round trip is the minimum over the last one or two windows of this length, so
    /// a route that got slower is noticed within 20 s.
    static let rttWindowNs: UInt64 = 10_000_000_000

    private struct Sent: Sendable {
        let seq: UInt32
        let bytes: Int
        let sentNs: UInt64
    }

    private var sent: [Sent] = []  // oldest first
    public private(set) var unackedBytes = 0
    private var rttCurrent: UInt64?
    private var rttPrevious: UInt64?
    private var windowStartNs: UInt64?

    public init() {}

    public var unackedFrames: Int { sent.count }

    public var minRttNs: UInt64? {
        switch (rttCurrent, rttPrevious) {
        case let (current?, previous?): return min(current, previous)
        case let (current, previous): return current ?? previous
        }
    }

    public var maxQueueAgeNs: UInt64 {
        guard let rtt = minRttNs else { return Self.defaultQueueAgeNs }
        return max(Self.minQueueAgeNs, rtt + Self.queueSlackNs)
    }

    /// Whether to encode a new frame now.
    public func hasRoom(nowNs: UInt64) -> Bool {
        guard let oldest = sent.first else { return true }
        let age = nowNs >= oldest.sentNs ? nowNs - oldest.sentNs : 0
        return unackedBytes < Self.softCapBytes && age < maxQueueAgeNs
    }

    /// Whether an already encoded frame may still go out. Dropping it would break the reference
    /// chain and cost a keyframe, so only a pipe that is stuck refuses it.
    public func accepts(bytes: Int) -> Bool {
        sent.isEmpty || unackedBytes + bytes <= Self.hardCapBytes
    }

    public mutating func noteSent(seq: UInt32, bytes: Int, nowNs: UInt64) {
        sent.append(Sent(seq: seq, bytes: bytes, sentNs: nowNs))
        unackedBytes += bytes
    }

    /// Frees every frame up to and including `seq`. Returns whether anything was freed.
    @discardableResult
    public mutating func ack(upTo seq: UInt32, nowNs: UInt64) -> Bool {
        var acked: Sent?
        while let first = sent.first, Int32(bitPattern: seq &- first.seq) >= 0 {
            sent.removeFirst()
            unackedBytes -= first.bytes
            acked = first
        }
        guard let acked else { return false }
        noteRtt(nowNs >= acked.sentNs ? nowNs - acked.sentNs : 0, nowNs: nowNs)
        return true
    }

    private mutating func noteRtt(_ rtt: UInt64, nowNs: UInt64) {
        if let start = windowStartNs, nowNs &- start < Self.rttWindowNs {
            rttCurrent = min(rttCurrent ?? rtt, rtt)
            return
        }
        rttPrevious = rttCurrent
        rttCurrent = rtt
        windowStartNs = nowNs
    }
}
