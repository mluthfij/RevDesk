import Foundation

public enum H264BitstreamError: Error {
    case endOfData
    case invalidCode
    case unsupported(String)
}

/// Reads bits MSB-first from an RBSP (emulation prevention already removed).
public struct BitReader {
    private let bytes: [UInt8]
    private var bitPosition = 0

    public init(_ bytes: [UInt8]) { self.bytes = bytes }

    public var bitsRemaining: Int { bytes.count * 8 - bitPosition }

    public mutating func u(_ count: Int) throws -> UInt32 {
        precondition(count >= 0 && count <= 32)
        guard bitsRemaining >= count else { throw H264BitstreamError.endOfData }
        var value: UInt32 = 0
        for _ in 0..<count {
            let byte = bytes[bitPosition >> 3]
            let bit = (byte >> (7 - UInt8(bitPosition & 7))) & 1
            value = (value << 1) | UInt32(bit)
            bitPosition += 1
        }
        return value
    }

    /// Unsigned Exp-Golomb, limited to 32-bit values (more leading zeros means corrupt data).
    public mutating func ue() throws -> UInt32 {
        var leadingZeros = 0
        while try u(1) == 0 {
            leadingZeros += 1
            if leadingZeros > 31 { throw H264BitstreamError.invalidCode }
        }
        guard leadingZeros > 0 else { return 0 }
        let suffix = UInt64(try u(leadingZeros))
        return UInt32((UInt64(1) << UInt64(leadingZeros)) - 1 + suffix)
    }

    public mutating func se() throws -> Int32 {
        let code = Int64(try ue())
        return Int32(code & 1 == 1 ? (code + 1) / 2 : -(code / 2))
    }
}

/// Writes bits MSB-first; `bytes` is the RBSP (add emulation prevention before shipping).
public struct BitWriter {
    public private(set) var bytes: [UInt8] = []
    private var current: UInt8 = 0
    private var filled = 0

    public init() {}

    public mutating func u(_ count: Int, _ value: UInt32) {
        precondition(count >= 0 && count <= 32)
        guard count > 0 else { return }
        for shift in stride(from: count - 1, through: 0, by: -1) {
            current = (current << 1) | UInt8((value >> UInt32(shift)) & 1)
            filled += 1
            if filled == 8 {
                bytes.append(current)
                current = 0
                filled = 0
            }
        }
    }

    public mutating func ue(_ value: UInt32) {
        let codeNum = UInt64(value) + 1
        let bitLength = 64 - codeNum.leadingZeroBitCount
        u(bitLength - 1, 0)
        // Write codeNum in `bitLength` bits (may exceed 32 bits for huge values; split safely).
        if bitLength > 32 {
            u(bitLength - 32, UInt32(codeNum >> 32))
            u(32, UInt32(truncatingIfNeeded: codeNum))
        } else {
            u(bitLength, UInt32(codeNum))
        }
    }

    public mutating func se(_ value: Int32) {
        let mapped = value > 0 ? UInt32(2 * Int64(value) - 1) : UInt32(-2 * Int64(value))
        ue(mapped)
    }

    /// rbsp_trailing_bits(): a stop bit then zero padding to the byte boundary.
    public mutating func trailingBits() {
        u(1, 1)
        while filled != 0 { u(1, 0) }
    }
}

public enum H264Bitstream {
    /// EBSP -> RBSP: drops the 0x03 inserted after every `00 00`.
    public static func removeEmulationPrevention<C: Collection>(_ ebsp: C) -> [UInt8] where C.Element == UInt8 {
        var out = [UInt8]()
        out.reserveCapacity(ebsp.count)
        var zeros = 0
        for byte in ebsp {
            if zeros >= 2, byte == 0x03 {
                zeros = 0
                continue
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// RBSP -> EBSP: inserts 0x03 wherever `00 00` would be followed by a byte <= 0x03.
    public static func addEmulationPrevention(_ rbsp: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(rbsp.count + rbsp.count / 64 + 1)
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2, byte <= 0x03 {
                out.append(0x03)
                zeros = 0
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }
}

/// Rewrites an H.264 SPS so its VUI declares `max_num_reorder_frames = 0` and the smallest legal
/// `max_dec_frame_buffering`. Without that hint many Android hardware decoders hold several
/// decoded frames in the DPB before outputting them, which adds 1–16 frames of latency even
/// though our stream has no B-frames. Every other field is copied bit-for-bit.
public enum H264SpsRewriter {
    public struct BitstreamRestriction: Equatable {
        public var motionVectorsOverPicBoundaries: Bool
        public var maxBytesPerPicDenom: UInt32
        public var maxBitsPerMbDenom: UInt32
        public var log2MaxMvLengthHorizontal: UInt32
        public var log2MaxMvLengthVertical: UInt32
        public var maxNumReorderFrames: UInt32
        public var maxDecFrameBuffering: UInt32
    }

    public struct TimingInfo: Equatable {
        public var numUnitsInTick: UInt32
        public var timeScale: UInt32
    }

    public struct Info: Equatable {
        public var profileIdc: UInt32
        public var levelIdc: UInt32
        public var width: Int
        public var height: Int
        public var maxNumRefFrames: UInt32
        public var hasVui: Bool
        public var timingInfo: TimingInfo?
        public var colourMatrix: UInt32?
        public var bitstreamRestriction: BitstreamRestriction?
    }

    private static let highProfiles: Set<UInt32> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]

    public static func parse(_ sps: Data) -> Info? {
        try? walk(sps, rewrite: false).info
    }

    /// Returns nil when the SPS uses features we do not rewrite (scaling matrices) or is malformed;
    /// callers then keep the original SPS.
    public static func withLowLatencyVui(_ sps: Data) -> Data? {
        guard let result = try? walk(sps, rewrite: true), let payload = result.rbsp else { return nil }
        return Data([sps[sps.startIndex]]) + Data(H264Bitstream.addEmulationPrevention(payload))
    }

    /// Walks the SPS syntax once. In rewrite mode every parsed field is re-emitted into a writer,
    /// so the output is identical up to the VUI, where the bitstream restriction is replaced.
    private static func walk(_ sps: Data, rewrite: Bool) throws -> (info: Info, rbsp: [UInt8]?) {
        guard let header = sps.first, header & 0x1F == AnnexBConverter.NalType.sps, sps.count > 4 else {
            throw H264BitstreamError.unsupported("not an SPS")
        }
        var r = BitReader(H264Bitstream.removeEmulationPrevention(sps.dropFirst()))
        var w = BitWriter()

        func cu(_ n: Int) throws -> UInt32 {
            let v = try r.u(n)
            if rewrite { w.u(n, v) }
            return v
        }
        func cue() throws -> UInt32 {
            let v = try r.ue()
            if rewrite { w.ue(v) }
            return v
        }
        func cse() throws {
            let v = try r.se()
            if rewrite { w.se(v) }
        }
        func hrdParameters() throws {
            let cpbCount = try cue()
            guard cpbCount <= 31 else { throw H264BitstreamError.invalidCode }
            _ = try cu(4)
            _ = try cu(4)
            for _ in 0...cpbCount {
                _ = try cue()
                _ = try cue()
                _ = try cu(1)
            }
            _ = try cu(5)
            _ = try cu(5)
            _ = try cu(5)
            _ = try cu(5)
        }

        let profile = try cu(8)
        _ = try cu(8)  // constraint_set flags + reserved_zero_2bits
        let level = try cu(8)
        guard try cue() <= 31 else { throw H264BitstreamError.invalidCode }  // seq_parameter_set_id

        var chromaFormatIdc: UInt32 = 1
        var separateColourPlane = false
        if highProfiles.contains(profile) {
            chromaFormatIdc = try cue()
            guard chromaFormatIdc <= 3 else { throw H264BitstreamError.invalidCode }
            if chromaFormatIdc == 3 { separateColourPlane = try cu(1) == 1 }
            _ = try cue()  // bit_depth_luma_minus8
            _ = try cue()  // bit_depth_chroma_minus8
            _ = try cu(1)  // qpprime_y_zero_transform_bypass_flag
            if try cu(1) == 1 { throw H264BitstreamError.unsupported("seq_scaling_matrix_present_flag") }
        }

        _ = try cue()  // log2_max_frame_num_minus4
        let pocType = try cue()
        switch pocType {
        case 0:
            _ = try cue()
        case 1:
            _ = try cu(1)
            try cse()
            try cse()
            let cycle = try cue()
            guard cycle <= 255 else { throw H264BitstreamError.invalidCode }
            for _ in 0..<cycle { try cse() }
        case 2:
            break
        default:
            throw H264BitstreamError.invalidCode
        }

        let maxNumRefFrames = try cue()
        _ = try cu(1)  // gaps_in_frame_num_value_allowed_flag
        let widthInMbs = try cue() + 1
        let heightInMapUnits = try cue() + 1
        let frameMbsOnly = try cu(1)
        if frameMbsOnly == 0 { _ = try cu(1) }  // mb_adaptive_frame_field_flag
        _ = try cu(1)  // direct_8x8_inference_flag

        var crop = (left: UInt32(0), right: UInt32(0), top: UInt32(0), bottom: UInt32(0))
        if try cu(1) == 1 {
            crop = (try cue(), try cue(), try cue(), try cue())
        }

        let chromaArrayType = separateColourPlane ? 0 : chromaFormatIdc
        let subWidthC: UInt32 = chromaFormatIdc == 3 ? 1 : 2
        let subHeightC: UInt32 = chromaFormatIdc == 1 ? 2 : 1
        let cropUnitX: UInt32 = chromaArrayType == 0 ? 1 : subWidthC
        let cropUnitY: UInt32 = (chromaArrayType == 0 ? 1 : subHeightC) * (2 - frameMbsOnly)
        let fullWidth = Int(widthInMbs) * 16
        let fullHeight = Int(2 - frameMbsOnly) * Int(heightInMapUnits) * 16
        let width = fullWidth - Int(cropUnitX * (crop.left + crop.right))
        let height = fullHeight - Int(cropUnitY * (crop.top + crop.bottom))
        guard width > 0, height > 0 else { throw H264BitstreamError.invalidCode }

        var info = Info(
            profileIdc: profile, levelIdc: level, width: width, height: height,
            maxNumRefFrames: maxNumRefFrames, hasVui: false, timingInfo: nil, colourMatrix: nil, bitstreamRestriction: nil)

        let vuiPresent = try r.u(1) == 1
        if rewrite { w.u(1, 1) }  // the rewritten SPS always carries a VUI
        info.hasVui = vuiPresent

        if vuiPresent {
            if try cu(1) == 1, try cu(8) == 255 {  // aspect_ratio_info_present_flag / aspect_ratio_idc
                _ = try cu(16)
                _ = try cu(16)
            }
            if try cu(1) == 1 { _ = try cu(1) }  // overscan
            if try cu(1) == 1 {  // video_signal_type_present_flag
                _ = try cu(3)
                _ = try cu(1)
                if try cu(1) == 1 {
                    _ = try cu(8)
                    _ = try cu(8)
                    info.colourMatrix = try cu(8)
                }
            }
            if try cu(1) == 1 {  // chroma_loc_info_present_flag
                _ = try cue()
                _ = try cue()
            }
            if try cu(1) == 1 {  // timing_info_present_flag
                let units = try cu(32)
                let scale = try cu(32)
                _ = try cu(1)
                info.timingInfo = TimingInfo(numUnitsInTick: units, timeScale: scale)
            }
            let nalHrd = try cu(1) == 1
            if nalHrd { try hrdParameters() }
            let vclHrd = try cu(1) == 1
            if vclHrd { try hrdParameters() }
            if nalHrd || vclHrd { _ = try cu(1) }  // low_delay_hrd_flag
            _ = try cu(1)  // pic_struct_present_flag
            if try r.u(1) == 1 {  // bitstream_restriction_flag (re-emitted below)
                info.bitstreamRestriction = BitstreamRestriction(
                    motionVectorsOverPicBoundaries: try r.u(1) == 1,
                    maxBytesPerPicDenom: try r.ue(),
                    maxBitsPerMbDenom: try r.ue(),
                    log2MaxMvLengthHorizontal: try r.ue(),
                    log2MaxMvLengthVertical: try r.ue(),
                    maxNumReorderFrames: try r.ue(),
                    maxDecFrameBuffering: try r.ue())
            }
        } else if rewrite {
            // aspect, overscan, video signal, chroma loc, timing, nal hrd, vcl hrd, pic_struct: all absent.
            w.u(8, 0)
        }

        guard rewrite else { return (info, nil) }

        let existing = info.bitstreamRestriction
        w.u(1, 1)  // bitstream_restriction_flag
        w.u(1, (existing?.motionVectorsOverPicBoundaries ?? true) ? 1 : 0)
        w.ue(existing?.maxBytesPerPicDenom ?? 2)
        w.ue(existing?.maxBitsPerMbDenom ?? 1)
        w.ue(existing?.log2MaxMvLengthHorizontal ?? 16)
        w.ue(existing?.log2MaxMvLengthVertical ?? 16)
        w.ue(0)  // max_num_reorder_frames: no B-frames, output every frame immediately
        w.ue(max(1, maxNumRefFrames))  // max_dec_frame_buffering (must be >= max_num_ref_frames)
        w.trailingBits()
        return (info, w.bytes)
    }
}
