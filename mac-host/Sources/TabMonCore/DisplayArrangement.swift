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

/// How the TabMon display sits among the Mac's own displays.
public enum DisplayArrangement: Equatable, Sendable {
    /// Not in use: macOS waits for the user to pick Extend or Mirror, or it was turned off.
    case offline
    /// A desktop of its own. `isMain` when macOS put the menu bar on the tablet.
    case extended(isMain: Bool)
    /// "Share entire screen" with a Mac display as the source: the Mac keeps its own resolution and
    /// the tablet shows a copy of it.
    case mirrorOfMac(source: UInt32)
    /// "Share entire screen" with the tablet as the source: these Mac displays dropped to the
    /// tablet's size. macOS picks this by itself; TabMon turns it around.
    case macMirrorsTablet(macDisplays: [UInt32])

    public static func classify(tablet: DisplayFacts, tabletIsMain: Bool, others: [DisplayFacts]) -> DisplayArrangement {
        let followers = others.filter { $0.mirrors == tablet.id }.map(\.id)
        if !followers.isEmpty { return .macMirrorsTablet(macDisplays: followers) }
        if tablet.mirrors != 0 { return .mirrorOfMac(source: tablet.mirrors) }
        guard tablet.isOnline else { return .offline }
        return .extended(isMain: tabletIsMain)
    }

    /// The display whose picture goes to the tablet: in a mirror with the Mac as source that Mac
    /// display (so the tablet gets the Mac's full picture, scaled once), otherwise the TabMon display.
    public func captureSource(tablet: UInt32) -> UInt32 {
        if case .mirrorOfMac(let source) = self { return source }
        return tablet
    }
}

/// What TabMon changes so the Mac keeps its own size.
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

/// Fitting one picture inside another without distortion.
public enum AspectFit {
    /// Below this relative difference two shapes count as the same, so rounding never adds bars.
    static let sameShapeTolerance = 0.005

    /// Where a picture of `source` size lands inside `canvas` when scaled to fit and centered.
    /// Edges fall on even pixels so the 4:2:0 chroma of the video lines up with them.
    public static func contentRect(source: CGSize, canvas: CGSize) -> CGRect {
        let full = CGRect(origin: .zero, size: canvas)
        guard source.width > 0, source.height > 0, canvas.width > 0, canvas.height > 0 else { return full }
        let sourceShape = source.width / source.height
        let canvasShape = canvas.width / canvas.height
        guard abs(sourceShape / canvasShape - 1) > sameShapeTolerance else { return full }
        let scale = min(canvas.width / source.width, canvas.height / source.height)
        let width = min(canvas.width, even(source.width * scale))
        let height = min(canvas.height, even(source.height * scale))
        let x = evenDown((canvas.width - width) / 2)
        let y = evenDown((canvas.height - height) / 2)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// The area in global points that a whole `canvas` stands for when `display` is shown fitted
    /// inside it: `display` itself when the shapes match, a little larger when there are bars.
    public static func canvasArea(display: CGRect, canvas: CGSize) -> CGRect {
        let content = contentRect(source: display.size, canvas: canvas)
        guard content.size != canvas, content.width > 0, content.height > 0 else { return display }
        let sx = display.width / content.width
        let sy = display.height / content.height
        return CGRect(
            x: display.minX - content.minX * sx, y: display.minY - content.minY * sy,
            width: canvas.width * sx, height: canvas.height * sy)
    }

    private static func even(_ value: Double) -> Double { (value / 2).rounded() * 2 }
    private static func evenDown(_ value: Double) -> Double { (value / 2).rounded(.down) * 2 }
}
