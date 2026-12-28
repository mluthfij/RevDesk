import CoreGraphics
import Foundation

/// One display as CoreGraphics reports it, reduced to what the arrangement logic needs.
public struct DisplayFacts: Equatable, Sendable {
    public let id: UInt32
    public let isOnline: Bool
    /// The display this one mirrors; 0 when it shows its own desktop.
    public let mirrors: UInt32
    public let isBuiltin: Bool

    public init(id: UInt32, isOnline: Bool, mirrors: UInt32 = 0, isBuiltin: Bool = false) {
        self.id = id
        self.isOnline = isOnline
        self.mirrors = mirrors
        self.isBuiltin = isBuiltin
    }
}

/// How the RevDesk display sits among the Mac's own displays.
public enum DisplayArrangement: Equatable, Sendable {
    /// Not in use: macOS waits for the user to pick Extend or Mirror, or it was turned off.
    case offline
    /// A desktop of its own. `isMain` when macOS put the menu bar on the tablet.
    case extended(isMain: Bool)
    /// "Share entire screen" with a Mac display as the source: the Mac keeps its own resolution and
    /// the tablet shows a copy of it.
    case mirrorOfMac(source: UInt32)
    /// "Share entire screen" with the tablet as the source: these Mac displays dropped to the
    /// tablet's size. macOS picks this by itself; RevDesk turns it around.
    case macMirrorsTablet(macDisplays: [UInt32])

    public static func classify(tablet: DisplayFacts, tabletIsMain: Bool, others: [DisplayFacts]) -> DisplayArrangement {
        let followers = others.filter { $0.mirrors == tablet.id }.map(\.id)
        if !followers.isEmpty { return .macMirrorsTablet(macDisplays: followers) }
        if tablet.mirrors != 0 { return .mirrorOfMac(source: tablet.mirrors) }
        guard tablet.isOnline else { return .offline }
        return .extended(isMain: tabletIsMain)
    }

    /// The display whose picture goes to the tablet: in a mirror with the Mac as source that Mac
    /// display (so the tablet gets the Mac's full picture, scaled once), otherwise the RevDesk display.
    public func captureSource(tablet: UInt32) -> UInt32 {
        if case .mirrorOfMac(let source) = self { return source }
        return tablet
    }
}

/// What RevDesk changes so the Mac keeps its own size.
public enum ArrangementFix: Equatable, Sendable {
    case none
    /// Make `source` the mirror source again, back in its own mode; the tablet and `alsoMirror`
    /// mirror it instead of the other way round.
    case makeMacTheSource(source: UInt32, alsoMirror: [UInt32])
    /// Keep the menu bar on the Mac (only when the display first comes online, as before).
    case moveMenuBarToMac

    public static func decide(
        _ arrangement: DisplayArrangement, builtin: UInt32?, firstLook: Bool
    ) -> ArrangementFix {
        switch arrangement {
        case .macMirrorsTablet(let macDisplays):
            let source = macDisplays.first(where: { $0 == builtin }) ?? macDisplays[0]
            return .makeMacTheSource(source: source, alsoMirror: macDisplays.filter { $0 != source })
        case .extended(isMain: true) where firstLook:
            return .moveMenuBarToMac
        default:
            return .none
        }
    }
}

/// Comparing the shapes of a display and the video frame. A display of another shape (the
/// Mac's own, when the tablet mirrors it) is stretched to fill the frame, so the tablet shows
/// all of it with no bars.
public enum AspectRatio {
    /// Below this relative difference two shapes count as the same, so rounding is ignored.
    static let tolerance = 0.005

    /// Whether `a` and `b` have the same shape. An empty size matches anything.
    public static func matches(_ a: CGSize, _ b: CGSize) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return true }
        return abs((a.width / a.height) / (b.width / b.height) - 1) <= tolerance
    }
}
