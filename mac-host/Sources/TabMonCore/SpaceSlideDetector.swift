import CoreGraphics
import Foundation

/// Tells when another display is sliding between Spaces, from the on-screen window list.
///
/// During that slide macOS lays the other display's Spaces side by side in global coordinates,
/// so their windows and desktop pictures pass over our display's rectangle. ScreenCaptureKit
/// then paints them into our display's frames as black rectangles, and some stay there after the
/// slide, because it only redraws the regions that change. Measured on macOS 27.
///
/// The sign is a desktop picture of another display (a window below the normal levels, the size
/// of that display) that is not at that display's origin and crosses our display. Desktop
/// pictures sit still except in a Space slide. Displays the same size as ours are skipped:
/// their desktop pictures cannot be told from ours, and ours moving is our own swipe, which must
/// stay live.
public enum SpaceSlideDetector {
    public struct Window: Equatable {
        public var layer: Int
        public var bounds: CGRect

        public init(layer: Int, bounds: CGRect) {
            self.layer = layer
            self.bounds = bounds
        }
    }

    public static func otherDisplaySliding(windows: [Window], displays: [CGRect], own: CGRect) -> Bool {
        let others = displays.filter { $0 != own && !sameSize($0.size, own.size) }
        guard !others.isEmpty else { return false }
        for window in windows where window.layer < 0 && window.bounds.intersects(own) {
            for display in others where sameSize(window.bounds.size, display.size) {
                if !samePoint(window.bounds.origin, display.origin) { return true }
            }
        }
        return false
    }

    private static func sameSize(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    private static func samePoint(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) < 0.5 && abs(a.y - b.y) < 0.5
    }
}
