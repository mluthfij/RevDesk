import Foundation
import RevDeskCore

/// The Mac's sound between the network and the speaker (as the Android client's `AudioPlayer`):
/// IMA-ADPCM frames are decoded as they arrive, at most `maxPackets` wait (the oldest go first, so
/// sound never lags behind the picture), and playback starts once `prebufferPackets` are in.
/// Duplicate and late frames are dropped. Thread-safe: the network enqueues, the audio thread pulls.
public final class AudioPacketQueue: @unchecked Sendable {
    public static let maxPackets = 6
    public static let prebufferPackets = 2

    private let lock = NSLock()
    /// Interleaved stereo Float32 samples waiting to be played.
    private var samples: [Float] = []
    private var readIndex = 0
    private var lastSeq: UInt32?
    private var playing = false
    public private(set) var underruns = 0
    public private(set) var dropped = 0

    private let packetSamples = AudioConstants.samplesPerPacket * AudioConstants.channels

    public init() {}

    public func reset() {
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            readIndex = 0
            lastSeq = nil
            playing = false
        }
    }

    /// One self-contained frame (UDP "TA" payload or TCP audio frame). False if it was not usable.
    @discardableResult
    public func enqueue(_ frame: Data) -> Bool {
        guard let decoded = try? ImaAdpcmCodec.decodeFrame(frame) else { return false }
        let seq = decoded.header.seq
        let floats = decoded.samples.map { Float($0) / 32_768 }
        return lock.withLock {
            if let last = lastSeq, FrameReassembler.seqDiff(seq, last) <= 0 {
                dropped += 1
                return false
            }
            lastSeq = seq
            if readIndex > 0 && readIndex >= samples.count / 2 {
                samples.removeFirst(readIndex)
                readIndex = 0
            }
            samples.append(contentsOf: floats)
            let limit = Self.maxPackets * packetSamples
            let queued = samples.count - readIndex
            if queued > limit {
                readIndex += queued - limit  // drop the oldest
                readIndex -= readIndex % AudioConstants.channels
                dropped += 1
            }
            return true
        }
    }

    /// Fills `left` / `right` with `frames` samples; silence while prebuffering or starved.
    public func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        lock.lock()
        defer { lock.unlock() }
        let queuedFrames = (samples.count - readIndex) / AudioConstants.channels
        if !playing {
            if queuedFrames >= Self.prebufferPackets * AudioConstants.samplesPerPacket {
                playing = true
            } else {
                left.update(repeating: 0, count: frames)
                right.update(repeating: 0, count: frames)
                return
            }
        }
        let n = min(frames, queuedFrames)
        for i in 0..<n {
            left[i] = samples[readIndex + 2 * i]
            right[i] = samples[readIndex + 2 * i + 1]
        }
        readIndex += n * AudioConstants.channels
        if n < frames {
            (left + n).update(repeating: 0, count: frames - n)
            (right + n).update(repeating: 0, count: frames - n)
            underruns += 1
            playing = false  // build the cushion up again
        }
    }

    public var queuedPackets: Int {
        lock.withLock { (samples.count - readIndex) / packetSamples }
    }
}
