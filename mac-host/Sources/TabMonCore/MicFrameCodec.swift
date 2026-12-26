import Foundation

/// The tablet's microphone on the wire: mono IMA-ADPCM at 16 kHz, 20 ms per frame, sent in
/// `micFrame` over the control channel (so it works the same over LAN, USB, VPN and WSS).
///
/// Layout (same header as the Mac → tablet audio frame, one channel):
/// seq u32 · sampleRate u16 · channels u8 (1) · flags u8 · sampleCount u16 ·
/// predictor i16 · stepIndex u8 · reserved u8 · ceil(sampleCount / 2) bytes, low nibble first.
/// Each frame carries the codec state before its first sample, so a lost frame never corrupts the next.
public enum MicFrameCodec {
    public static let sampleRate = 16_000
    public static let samplesPerFrame = 320  // 20 ms
    public static let maxSamplesPerFrame = 1_024

    public static func frameByteSize(sampleCount: Int) -> Int {
        AudioConstants.frameHeaderSize + AudioConstants.channelStateSize + (sampleCount + 1) / 2
    }

    /// Stateful encoder (the tablet's side; also used by tests to produce golden vectors).
    public struct Encoder: Sendable {
        private var predictor = 0
        private var stepIndex = 0

        public init() {}

        public mutating func encode(seq: UInt32, samples: [Int16]) -> Data? {
            guard !samples.isEmpty, samples.count <= MicFrameCodec.maxSamplesPerFrame else { return nil }
            var w = ByteWriter(capacity: MicFrameCodec.frameByteSize(sampleCount: samples.count))
            w.u32(seq)
            w.u16(UInt16(MicFrameCodec.sampleRate))
            w.u8(1)
            w.u8(0)
            w.u16(UInt16(samples.count))
            w.i16(Int16(predictor))
            w.u8(UInt8(stepIndex))
            w.u8(0)
            var i = 0
            while i < samples.count {
                let low = ImaAdpcmCodec.encodeSample(samples[i], predictor: &predictor, stepIndex: &stepIndex)
                var high = 0
                if i + 1 < samples.count {
                    high = ImaAdpcmCodec.encodeSample(samples[i + 1], predictor: &predictor, stepIndex: &stepIndex)
                }
                w.u8(UInt8((low & 0x0F) | ((high & 0x0F) << 4)))
                i += 2
            }
            return w.data
        }
    }

    public struct Frame: Equatable, Sendable {
        public var seq: UInt32
        public var samples: [Int16]
    }

    public static func decode(_ data: Data) throws -> Frame {
        var r = ByteReader(data)
        let seq = try r.u32()
        let rate = try r.u16()
        let channels = try r.u8()
        _ = try r.u8()
        let count = Int(try r.u16())
        guard rate == UInt16(sampleRate) else { throw ProtocolError.invalidValue("mic sampleRate=\(rate)") }
        guard channels == 1 else { throw ProtocolError.invalidValue("mic channels=\(channels)") }
        guard count >= 1, count <= maxSamplesPerFrame else { throw ProtocolError.invalidValue("mic sampleCount=\(count)") }
        guard data.count == frameByteSize(sampleCount: count) else {
            throw ProtocolError.invalidValue("mic frame size=\(data.count)")
        }
        var predictor = Int(try r.i16())
        var stepIndex = Int(try r.u8())
        _ = try r.u8()
        guard (0...88).contains(stepIndex) else { throw ProtocolError.invalidValue("mic stepIndex=\(stepIndex)") }
        var samples = [Int16]()
        samples.reserveCapacity(count)
        while samples.count < count {
            let packed = Int(try r.u8())
            samples.append(ImaAdpcmCodec.decodeNibble(packed & 0x0F, predictor: &predictor, stepIndex: &stepIndex))
            if samples.count < count {
                samples.append(ImaAdpcmCodec.decodeNibble(packed >> 4, predictor: &predictor, stepIndex: &stepIndex))
            }
        }
        return Frame(seq: seq, samples: samples)
    }
}
