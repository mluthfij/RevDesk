import Foundation

/// Selectable virtual display resolution presets on the Mac host.
/// `auto` adapts the virtual display to the connecting tablet's advertised screen size.
public enum DisplayPreset: String, CaseIterable, Codable, Sendable {
    case auto
    case hd1280x800
    case fhd1920x1200
    case matepad2200x1440
    case qhd2560x1600

    public var label: String {
        switch self {
        case .auto: return "Auto (match tablet)"
        case .hd1280x800: return "1280 × 800 (SM-T285)"
        case .fhd1920x1200: return "1920 × 1200 (Full HD+)"
        case .matepad2200x1440: return "2200 × 1440 (MatePad 11.5\")"
        case .qhd2560x1600: return "2560 × 1600 (QHD+)"
        }
    }

    /// Fixed pixel dimensions for explicit presets; `nil` for `.auto`.
    public var size: (width: Int, height: Int)? {
        switch self {
        case .auto: return nil
        case .hd1280x800: return (1_280, 800)
        case .fhd1920x1200: return (1_920, 1_200)
        case .matepad2200x1440: return (2_200, 1_440)
        case .qhd2560x1600: return (2_560, 1_600)
        }
    }

    /// Normalizes a tablet-requested size to landscape, preserves aspect ratio when downscaling
    /// to protocol bounds, and rounds down to even dimensions required by H.264 4:2:0.
    public static func resolveClientSize(
        width: Int,
        height: Int,
        fallback: (width: Int, height: Int) = (ProtocolConstants.defaultWidth, ProtocolConstants.defaultHeight)
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return fallback }
        let minW = ProtocolConstants.widthRange.lowerBound
        let maxW = ProtocolConstants.widthRange.upperBound
        let minH = ProtocolConstants.heightRange.lowerBound
        let maxH = ProtocolConstants.heightRange.upperBound

        var w = max(width, height)
        var h = min(width, height)
        if w > maxW || h > maxH {
            let scale = min(Double(maxW) / Double(w), Double(maxH) / Double(h))
            w = Int((Double(w) * scale).rounded(.down))
            h = Int((Double(h) * scale).rounded(.down))
        }
        w = max(minW, min(maxW, w & ~1))
        h = max(minH, min(maxH, h & ~1))
        return (w, h)
    }
}
