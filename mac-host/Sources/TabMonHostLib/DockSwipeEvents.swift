import CoreGraphics
import Foundation

/// Posts "dock swipe" gesture events, the ones the Mac's trackpad sends for a three-finger swipe:
/// Spaces and Mission Control then move with the progress they carry instead of jumping.
///
/// There is no public API for this. On macOS 27 the gesture rides on an IOHIDEvent (type 23,
/// DockSwipe) attached to a CGEvent of type 30 with SkyLight's `SLEventSetIOHIDEvent`; the
/// CGEvent's own gesture fields are ignored. The layout was checked against a recording of the
/// real trackpad on macOS 27 and against Mac Mouse Fix's TouchSimulator. Everything is looked up
/// at run time: when a symbol is missing, or on an older macOS where the layout differs,
/// `isAvailable` is false and the caller falls back to the Ctrl+Arrow shortcuts.
final class DockSwipeEvents {
    enum Phase: UInt16 {
        case began = 1
        case changed = 2
        case ended = 4
        case cancelled = 8
    }

    enum Motion: Int {
        case horizontal = 1
        case vertical = 2
    }

    static let shared = DockSwipeEvents()

    private typealias CreateFn = @convention(c) (CFAllocator?, UInt32, UInt64, UInt32) -> Unmanaged<CFTypeRef>?
    private typealias SetIntFn = @convention(c) (CFTypeRef, UInt32, Int) -> Void
    private typealias SetFloatFn = @convention(c) (CFTypeRef, UInt32, Double) -> Void
    private typealias SetPhaseFn = @convention(c) (CFTypeRef, UInt16) -> Void
    private typealias AppendFn = @convention(c) (CFTypeRef, CFTypeRef, UInt32) -> Void
    private typealias AttachFn = @convention(c) (CGEvent, CFTypeRef) -> Void

    private struct Symbols {
        let create: CreateFn
        let setInt: SetIntFn
        let setFloat: SetFloatFn
        let setPhase: SetPhaseFn
        let append: AppendFn
        let attach: AttachFn
    }

    // IOHIDEventTypes.h / IOHIDEventFieldDefs.h: a field is (type << 16) | index.
    private static let dockSwipeType: UInt32 = 23
    private static let velocityType: UInt32 = 9
    private static let motionField: UInt32 = 23 << 16 | 1
    private static let progressField: UInt32 = 23 << 16 | 2
    private static let flavorField: UInt32 = 23 << 16 | 5
    private static let dockPrimaryFlavor = 3
    private static let velocityX: UInt32 = 9 << 16 | 0
    private static let velocityY: UInt32 = 9 << 16 | 1
    private static let velocityZ: UInt32 = 9 << 16 | 2
    private static let gestureEventType: UInt32 = 30

    private let symbols: Symbols?

    var isAvailable: Bool { symbols != nil }

    private init() {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else {
            symbols = nil
            return
        }
        _ = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        _ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        let handle = dlopen(nil, RTLD_NOW)
        func load<T>(_ name: String, _ type: T.Type) -> T? {
            guard let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: type)
        }
        guard let create = load("IOHIDEventCreate", CreateFn.self),
              let setInt = load("IOHIDEventSetIntegerValue", SetIntFn.self),
              let setFloat = load("IOHIDEventSetFloatValue", SetFloatFn.self),
              let setPhase = load("IOHIDEventSetPhase", SetPhaseFn.self),
              let append = load("IOHIDEventAppendEvent", AppendFn.self),
              let attach = load("SLEventSetIOHIDEvent", AttachFn.self)
        else {
            symbols = nil
            return
        }
        symbols = Symbols(create: create, setInt: setInt, setFloat: setFloat, setPhase: setPhase, append: append, attach: attach)
    }

    /// Builds one dock swipe event. `progress` is in screens (1.0 = a whole Space / Mission Control
    /// fully open), `velocity` in screens per second; the velocity is only sent with ended / cancelled.
    /// The event comes from `source`, so it carries the tablet's marker past the input lock.
    func event(motion: Motion, phase: Phase, progress: Double, velocity: Double, source: CGEventSource?) -> CGEvent? {
        guard let s = symbols,
              let hid = s.create(nil, Self.dockSwipeType, mach_absolute_time(), 0)?.takeRetainedValue(),
              let event = CGEvent(source: source),
              let type = CGEventType(rawValue: Self.gestureEventType)
        else { return nil }
        s.setPhase(hid, phase.rawValue)
        s.setInt(hid, Self.motionField, motion.rawValue)
        s.setInt(hid, Self.flavorField, Self.dockPrimaryFlavor)
        s.setFloat(hid, Self.progressField, progress)
        if phase == .ended || phase == .cancelled,
           let child = s.create(nil, Self.velocityType, mach_absolute_time(), 0)?.takeRetainedValue() {
            // The trackpad puts the release speed in both X and Y, signed like the progress.
            s.setFloat(child, Self.velocityX, velocity)
            s.setFloat(child, Self.velocityY, velocity)
            s.setFloat(child, Self.velocityZ, 0)
            s.append(hid, child, 0)
        }
        event.type = type
        s.attach(event, hid)
        return event
    }
}
