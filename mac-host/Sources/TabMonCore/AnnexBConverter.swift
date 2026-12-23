import Foundation

/// VideoToolbox emits AVCC (length-prefixed NAL units); Android's MediaCodec wants Annex-B
/// (start-code separated). This converts between the two without trusting the input.
public enum AnnexBConverter {
    public static let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    public enum NalType {
        public static let idr: UInt8 = 5
        public static let sei: UInt8 = 6
        public static let sps: UInt8 = 7
        public static let pps: UInt8 = 8
        public static let accessUnitDelimiter: UInt8 = 9
    }

    public static func nalType(_ nal: Data) -> UInt8 {
        guard let header = nal.first else { return 0 }
        return header & 0x1F
    }

    /// Splits AVCC sample data. Returns nil when a length prefix is invalid or runs past the end.
    public static func nalUnits(fromAVCC data: Data, nalLengthSize: Int) -> [Data]? {
        guard [1, 2, 4].contains(nalLengthSize) else { return nil }
        var units = [Data]()
        var index = data.startIndex
        while index < data.endIndex {
            guard data.endIndex - index >= nalLengthSize else { return nil }
            var length = 0
            for offset in 0..<nalLengthSize { length = (length << 8) | Int(data[index + offset]) }
            index += nalLengthSize
            guard length > 0, data.endIndex - index >= length else { return nil }
            units.append(data[index..<(index + length)])
            index += length
        }
        return units
    }

    /// Converts one encoded sample to Annex-B. On keyframes pass the parameter sets so the IDR is
    /// self-contained (the decoder can recover from any keyframe without the TCP config message).
    /// SEI and access-unit delimiters are dropped: the decoder does not need them.
    /// Returns empty Data for malformed input.
    public static func avccToAnnexB(
        sampleBufferData: Data,
        nalLengthSize: Int,
        prependSpsPps: (sps: Data, pps: Data)?,
        dropNalTypes: Set<UInt8> = [NalType.sei, NalType.accessUnitDelimiter]
    ) -> Data {
        guard let units = nalUnits(fromAVCC: sampleBufferData, nalLengthSize: nalLengthSize) else { return Data() }
        let kept = units.filter { !dropNalTypes.contains(nalType($0)) }
        guard !kept.isEmpty else { return Data() }

        var output = Data()
        output.reserveCapacity(sampleBufferData.count + 4 * (kept.count + 2) + (prependSpsPps.map { $0.sps.count + $0.pps.count } ?? 0))
        if let (sps, pps) = prependSpsPps {
            output.append(contentsOf: startCode)
            output.append(sps)
            output.append(contentsOf: startCode)
            output.append(pps)
        }
        for unit in kept {
            output.append(contentsOf: startCode)
            output.append(unit)
        }
        return output
    }

    /// Splits an Annex-B stream on 3- or 4-byte start codes.
    public static func nalUnits(fromAnnexB data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts = [(codeStart: Int, payloadStart: Int)]()
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                let codeStart = (i > 0 && bytes[i - 1] == 0) ? i - 1 : i
                starts.append((codeStart, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        var units = [Data]()
        for (n, start) in starts.enumerated() {
            let end = n + 1 < starts.count ? starts[n + 1].codeStart : bytes.count
            if end > start.payloadStart { units.append(Data(bytes[start.payloadStart..<end])) }
        }
        return units
    }
}
