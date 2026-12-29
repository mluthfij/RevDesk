import AppKit
import CoreGraphics
import Foundation
import RevDeskCore
import RevDeskHostLib

/// `revdesk-host --lock-test`: locks this Mac's keyboard and trackpad with the real LocalInputLock
/// for at most `LockTest.maxSeconds`, while a stand-in "tablet" nudges the cursor every second with
/// marked events. Proves on this macOS that the Mac's own input is blocked, that marked input still
/// flows, and that Ctrl+C / five clicks unlock, without a tablet. Never returns.
enum LockTest {
    static let maxSeconds = 30
    static let defaultSeconds = 20

    static func run(seconds requested: Int) -> Never {
        let seconds = min(max(requested, 5), maxSeconds)
        guard LocalInputLock.isPermitted else {
            print("""
                Key test requires Accessibility clearance for this terminal application.
                Open System Settings → Privacy & Security → Accessibility, enable Terminal (or iTerm), and then restart.
                """)
            exit(1)
        }

        // Fail-safe on top of the lock's own timer: whatever happens, this process (and with it the
        // event tap) is gone a few seconds after the limit.
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds + 8)) {
            print("\n Hard Limit reached: process terminated (eternal tap missing).")
            exit(3)
        }

        let lock = LocalInputLock()
        let tabletSource = CGEventSource(stateID: .hidSystemState)
        tabletSource?.userData = LocalInputLock.eventMarker
        tabletSource?.localEventsSuppressionInterval = 0
        var nudgeTimer: DispatchSourceTimer?
        var nudges = 0
        var states: [InputLockState] = []

        lock.onChange = { state, reason in
            states.append(state)
            switch state {
            case .locked:
                print("Try now: type, move trackpad, click, scroll, volume button.")
                print("   Cursor shifts on its own every second = input 'tablet' still escapes.")
                print("   Open with Ctrl+C, or click trackpad 5x fast. Auto-open in \(seconds) seconds.")
            case .lockedKeyboardOpen:
                print("⚠ Secure Input is active (password field or Secure Keyboard Entry). The keyboard remains unlocked and Ctrl+C cannot unlock the Mac. "
                    + "Trackpad stays locked; use 5 quick clicks.")
            case .unlocked:
                nudgeTimer?.cancel()
                report(lock.currentStats, reason: reason, nudges: nudges, sawSecureInput: states.contains(.lockedKeyboardOpen))
                exit(reason == .tapFailed ? 2 : 0)
            case .unavailable:
                break
            }
        }

        signal(SIGINT, SIG_IGN)
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            // Only reachable while unlocked or under Secure Input: a locked Ctrl+C never reaches Terminal.
            print("\n Ctrl+C to Terminal (unlocked, or Secure Keyboard Terminal Entry). Test terminated.")
            exit(130)
        }
        sigint.resume()

        print("""
            Mac key test (\(seconds) seconds, hard limit \(maxSeconds) seconds).
            Lock in three seconds, remove all buttons and fingers from the trackpad.
            """)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard lock.engage() else {
                print("macOS rejects the tap event. The key cannot be used on this Mac with permission now.")
                exit(2)
            }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler {
                guard let here = CGEvent(source: nil)?.location else { return }
                nudges += 1
                let next = CGPoint(x: here.x + (nudges % 2 == 0 ? -40 : 40), y: here.y)
                CGEvent(mouseEventSource: tabletSource, mouseType: .mouseMoved, mouseCursorPosition: next, mouseButton: .left)?
                    .post(tap: .cghidEventTap)
            }
            timer.resume()
            nudgeTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { lock.release(.timeLimit) }
        }
        dispatchMain()
    }

    private static func report(_ stats: LocalInputLock.Stats, reason: InputLockReason, nudges: Int, sawSecureInput: Bool) {
        print("""

            \(LocalInputLock.describe(reason)).
            Blocked from Mac: \(stats.keys) button, \(stats.pointer) motion/click, \(stats.scroll) scroll, \(stats.gestures) gestur, \(stats.system) media button (\(stats.other) lain-lain)
            Input "tablet": \(nudges) shift cursor sent, \(stats.fromTablet) event marked by tap
            Secure Input      : \(sawSecureInput ? "Could be active" : "disabled")

            Self-check:
              1. When locked, keyboard, trackpad, click and scroll Mac doesn't work?
              2. Cursor keeps shifting itself every second?
              3. Ctrl+C (or 5 clicks) unlocks immediately, and Mac is normal again?
            All three of them, they're safe here on the Mac.
            """)
    }
}
