import Foundation

/// Constants shared by Mac host and Android client for v1 IMA-ADPCM streaming.
public enum AudioConstants {
    public static let udpMagic: [UInt8] = [0x54, 0x41]  // "TA"
    public static let udpHeaderSize = 12  // magic(2) + version(1) + flags(1) + sessionId(8)
    public static let frameHeaderSize = 10  // seq(4) + sampleRate(2) + channels(1) + flags(1) + sampleCount(2)
    public static let channelStateSize = 4  // predictor(i16) + stepIndex(u8) + reserved(u8)
    public static let sampleRate = 48_000
    public static let channels = 2
    public static let samplesPerPacket = 960  // 20 ms at 48 kHz
    public static let maxSamplesPerPacket = 1_024

    public static func frameByteSize(sampleCount: Int, channels: Int = AudioConstants.channels) -> Int {
        frameHeaderSize + channels * channelStateSize + (sampleCount * channels + 1) / 2
    }

    public static func udpPacketSize(sampleCount: Int, channels: Int = AudioConstants.channels) -> Int {
        udpHeaderSize + frameByteSize(sampleCount: sampleCount, channels: channels)
    }
}

public struct AudioFrameHeader: Equatable, Sendable {
    public var seq: UInt32
    public var sampleRate: UInt16
    public var channels: UInt8
    public var flags: UInt8
    public var sampleCount: UInt16

    public init(seq: UInt32, sampleRate: UInt16, channels: UInt8, flags: UInt8 = 0, sampleCount: UInt16) {
        self.seq = seq
        self.sampleRate = sampleRate
        self.channels = channels
        self.flags = flags
        self.sampleCount = sampleCount
    }
}

public struct DecodedAudioFrame: Equatable, Sendable {
    public var header: AudioFrameHeader
    /// Interleaved stereo PCM16 samples: [L0, R0, L1, R1, ...].
    public var samples: [Int16]
}

/// Stateful stereo IMA-ADPCM encoder. Each emitted packet carries its starting predictor and
/// stepIndex per channel so a lost packet never corrupts subsequent packets on the decoder.
public struct ImaAdpcmEncoder: Sendable {
    private var predictorL: Int = 0
    private var stepIndexL: Int = 0
    private var predictorR: Int = 0
    private var stepIndexR: Int = 0

    public init() {}

    public mutating func reset() {
        predictorL = 0
        stepIndexL = 0
        predictorR = 0
        stepIndexR = 0
    }

    /// Encodes `interleavedSamples` only if at least one sample is non-zero; returns nil on
    /// exact digital silence so idle Mac audio does not consume Wi-Fi airtime.
    public mutating func encodePacketIfNonSilent(seq: UInt32, interleavedSamples: [Int16]) -> Data? {
        guard !ImaAdpcmCodec.isAllZero(interleavedSamples) else {
            reset()
            return nil
        }
        return encodePacket(seq: seq, interleavedSamples: interleavedSamples)
    }

    /// Encodes stereo interleaved PCM16 samples (count must be even, 1..1024 frames) into a
    /// self-contained wire `AudioFrame`.
    public mutating func encodePacket(seq: UInt32, interleavedSamples: [Int16]) -> Data? {
        let count = interleavedSamples.count
        guard count >= 2, count % 2 == 0 else { return nil }
        let frames = count / 2
        guard frames <= AudioConstants.maxSamplesPerPacket else { return nil }

        let totalBytes = AudioConstants.frameByteSize(sampleCount: frames, channels: 2)
        var writer = ByteWriter(capacity: totalBytes)
        writer.u32(seq)
        writer.u16(UInt16(AudioConstants.sampleRate))
        writer.u8(UInt8(AudioConstants.channels))
        writer.u8(0)
        writer.u16(UInt16(frames))
        // Record state BEFORE frame 0 so decoders can reproduce every frame independently.
        writer.i16(Int16(predictorL))
        writer.u8(UInt8(stepIndexL))
        writer.u8(0)
        writer.i16(Int16(predictorR))
        writer.u8(UInt8(stepIndexR))
        writer.u8(0)

        for i in 0..<frames {
            let left = ImaAdpcmCodec.encodeSample(interleavedSamples[i * 2], predictor: &predictorL, stepIndex: &stepIndexL)
            let right = ImaAdpcmCodec.encodeSample(interleavedSamples[i * 2 + 1], predictor: &predictorR, stepIndex: &stepIndexR)
            writer.u8(UInt8((left & 0x0F) | ((right & 0x0F) << 4)))
        }
        return writer.data
    }
}

/// Pure DVI/IMA-ADPCM tables, frame codec, and UDP "TA" framing.
public enum ImaAdpcmCodec {
    static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8,
    ]

    static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1_060, 1_166, 1_282, 1_411, 1_552, 1_707, 1_878, 2_066,
        2_272, 2_499, 2_749, 3_024, 3_327, 3_660, 4_026, 4_428, 4_871, 5_358,
        5_894, 6_484, 7_132, 7_845, 8_630, 9_493, 10_442, 11_487, 12_635, 13_899,
        15_289, 16_818, 18_500, 20_350, 22_385, 24_623, 27_086, 29_794, 32_767,
    ]

    public static func isAllZero(_ samples: [Int16]) -> Bool {
        for sample in samples where sample != 0 { return false }
        return true
    }

    static func encodeSample(_ sample: Int16, predictor: inout Int, stepIndex: inout Int) -> Int {
        let step = stepTable[stepIndex]
        var diff = Int(sample) - predictor
        var nibble = 0
        if diff < 0 {
            nibble = 8
            diff = -diff
        }
        var vpdiff = step >> 3
        if diff >= step {
            nibble |= 4
            diff -= step
            vpdiff += step
        }
        let stepHalf = step >> 1
        if diff >= stepHalf {
            nibble |= 2
            diff -= stepHalf
            vpdiff += stepHalf
        }
        let stepQuarter = step >> 2
        if diff >= stepQuarter {
            nibble |= 1
            vpdiff += stepQuarter
        }
        predictor += (nibble & 8) != 0 ? -vpdiff : vpdiff
        predictor = max(-32_768, min(32_767, predictor))
        stepIndex = max(0, min(88, stepIndex + indexTable[nibble]))
        return nibble
    }

    static func decodeNibble(_ nibble: Int, predictor: inout Int, stepIndex: inout Int) -> Int16 {
        let masked = nibble & 0x0F
        let step = stepTable[stepIndex]
        var vpdiff = step >> 3
        if (masked & 4) != 0 { vpdiff += step }
        if (masked & 2) != 0 { vpdiff += step >> 1 }
        if (masked & 1) != 0 { vpdiff += step >> 2 }
        predictor += (masked & 8) != 0 ? -vpdiff : vpdiff
        predictor = max(-32_768, min(32_767, predictor))
        stepIndex = max(0, min(88, stepIndex + indexTable[masked]))
        return Int16(predictor)
    }

    public static func decodeFrame(_ data: Data) throws -> DecodedAudioFrame {
        var r = ByteReader(data)
        let seq = try r.u32()
        let sampleRate = try r.u16()
        let channels = try r.u8()
        let flags = try r.u8()
        let sampleCount = try r.u16()
        guard sampleRate == UInt16(AudioConstants.sampleRate) else {
            throw ProtocolError.invalidValue("sampleRate=\(sampleRate)")
        }
        guard channels == UInt8(AudioConstants.channels) else {
            throw ProtocolError.invalidValue("channels=\(channels)")
        }
        guard sampleCount >= 1, Int(sampleCount) <= AudioConstants.maxSamplesPerPacket else {
            throw ProtocolError.invalidValue("sampleCount=\(sampleCount)")
        }
        let expectedTotal = AudioConstants.frameByteSize(sampleCount: Int(sampleCount), channels: Int(channels))
        guard data.count == expectedTotal else {
            throw ProtocolError.invalidValue("audio frame size=\(data.count), expected=\(expectedTotal)")
        }

        var predictorL = Int(try r.i16())
        var stepIndexL = Int(try r.u8())
        _ = try r.u8()
        var predictorR = Int(try r.i16())
        var stepIndexR = Int(try r.u8())
        _ = try r.u8()
        guard (0...88).contains(stepIndexL), (0...88).contains(stepIndexR) else {
            throw ProtocolError.invalidValue("stepIndex out of range")
        }

        let frames = Int(sampleCount)
        var samples = [Int16]()
        samples.reserveCapacity(frames * 2)
        for _ in 0..<frames {
            let packed = Int(try r.u8())
            samples.append(decodeNibble(packed & 0x0F, predictor: &predictorL, stepIndex: &stepIndexL))
            samples.append(decodeNibble((packed >> 4) & 0x0F, predictor: &predictorR, stepIndex: &stepIndexR))
        }
        return DecodedAudioFrame(
            header: AudioFrameHeader(seq: seq, sampleRate: sampleRate, channels: channels, flags: flags, sampleCount: sampleCount),
            samples: samples)
    }

    public static func wrapUdp(frame: Data, sessionId: UInt64) -> Data {
        var writer = ByteWriter(capacity: AudioConstants.udpHeaderSize + frame.count)
        writer.bytes(AudioConstants.udpMagic)
        writer.u8(ProtocolConstants.version)
        writer.u8(0)
        writer.u64(sessionId)
        writer.bytes(frame)
        return writer.data
    }

    public static func unwrapUdp(_ datagram: Data, expectedSessionId: UInt64) -> Data? {
        guard datagram.count >= AudioConstants.udpHeaderSize + AudioConstants.frameHeaderSize,
              datagram.count <= ProtocolConstants.maxUdpDatagram else { return nil }
        var r = ByteReader(datagram)
        guard let m0 = try? r.u8(), let m1 = try? r.u8(),
              m0 == AudioConstants.udpMagic[0], m1 == AudioConstants.udpMagic[1],
              let version = try? r.u8(), version == ProtocolConstants.version,
              (try? r.u8()) != nil,
              let sessionId = try? r.u64(), sessionId == expectedSessionId
        else { return nil }
        return r.rest()
    }
}
