import Foundation

/// Turns a tracked three-finger swipe from the tablet into the "dock swipe" progress macOS animates
/// Spaces and Mission Control with, the way the Mac's trackpad drives them.
///
/// Progress is in screens: 1.0 slides a whole Space across (or opens Mission Control fully). With a
/// gain of 1 the Space moves exactly as far as the fingers did across the tablet, so it stays under
/// them. Positive progress is fingers moving right (the Space on the left slides in) or up
/// (Mission Control); negative is left (the Space on the right) or down (App Exposé, or closing
/// Mission Control). Measured on macOS 27: an `ended` dock swipe always completes, whatever its
/// progress, and a `cancelled` one always snaps back, so the decision is made here.
public enum SwipeTracking {
    /// Screens of progress per screen of finger travel.
    public static let gain = 1.0
    /// Released past this much progress, the swipe completes unless flicked back.
    public static let commitProgress = 0.3
    /// Released moving at least this fast (screens per second) toward the progress, it completes
    /// even if it went only a little way, like a flick on the trackpad.
    public static let flickSpeed = 0.5
    /// Less progress than this has no direction yet: never completes.
    public static let minProgress = 0.02

    public static func progress(axis: SwipeAxis, travel: Int32) -> Double {
        let fraction = Double(travel) / InputMapping.fullScale
        return gain * (axis == .horizontal ? fraction : -fraction)
    }

    /// The fingers' speed at release in screens per second, signed like `progress`.
    public static func speed(axis: SwipeAxis, velocity: Int32) -> Double {
        progress(axis: axis, travel: velocity)
    }

    /// Whether a released swipe completes (true) or snaps back (false).
    public static func shouldComplete(progress: Double, speed: Double) -> Bool {
        guard abs(progress) >= minProgress else { return false }
        let towards = progress > 0 ? speed : -speed
        if towards <= -flickSpeed { return false }  // flicked back
        if towards >= flickSpeed { return true }
        return abs(progress) >= commitProgress
    }

    /// The keyboard shortcut direction for hosts that cannot post dock swipes (Ctrl+Arrow on
    /// release), in the tablet's swipe terms: fingers right is `.right`, up is `.up`.
    public static func direction(axis: SwipeAxis, progress: Double) -> SwipeDirection {
        switch axis {
        case .horizontal: return progress > 0 ? .right : .left
        case .vertical: return progress > 0 ? .up : .down
        }
    }
}
