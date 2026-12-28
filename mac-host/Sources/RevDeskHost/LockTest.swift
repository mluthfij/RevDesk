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
                Uji kunci butuh izin Accessibility untuk aplikasi terminal ini.
                Buka System Settings → Privacy & Security → Accessibility, aktifkan Terminal (atau iTerm), lalu jalankan lagi.
                """)
            exit(1)
        }

        // Fail-safe on top of the lock's own timer: whatever happens, this process (and with it the
        // event tap) is gone a few seconds after the limit.
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds + 8)) {
            print("\nBatas keras tercapai: proses dihentikan (event tap ikut hilang).")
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
                print("🔒 TERKUNCI. Coba sekarang: ketik, gerakkan trackpad, klik, scroll, tombol volume. Semuanya harus diam.")
                print("   Kursor bergeser sendiri tiap detik = input 'tablet' tetap lolos.")
                print("   Buka dengan Ctrl+C, atau klik trackpad 5x cepat. Terbuka otomatis dalam \(seconds) detik.")
            case .lockedKeyboardOpen:
                print("⚠️  Secure Input aktif (kolom password / Secure Keyboard Entry): keyboard lolos, Ctrl+C tidak terbaca. "
                    + "Trackpad tetap terkunci; pakai 5 klik cepat.")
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
            print("\nCtrl+C sampai ke Terminal (belum terkunci, atau Secure Keyboard Entry Terminal aktif). Uji dihentikan.")
            exit(130)
        }
        sigint.resume()

        print("""
            Uji kunci Mac (\(seconds) detik, batas keras \(maxSeconds) detik).
            Mengunci dalam 3 detik. Lepaskan semua tombol dan jari dari trackpad.
            """)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard lock.engage() else {
                print("❌ macOS menolak event tap. Kunci tidak bisa dipakai di Mac ini dengan izin sekarang.")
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

            🔓 Terbuka: \(LocalInputLock.describe(reason)).
            Diblokir dari Mac : \(stats.keys) tombol, \(stats.pointer) gerakan/klik, \(stats.scroll) scroll, \(stats.gestures) gestur, \(stats.system) tombol media (\(stats.other) lain-lain)
            Input "tablet"    : \(nudges) geseran kursor dikirim, \(stats.fromTablet) event bertanda terlihat oleh tap
            Secure Input      : \(sawSecureInput ? "sempat aktif" : "tidak aktif")

            Cek mandiri:
              1. Saat terkunci, keyboard, trackpad, klik dan scroll Mac tidak berfungsi?
              2. Kursor tetap bergeser sendiri tiap detik?
              3. Ctrl+C (atau 5 klik) langsung membuka kunci, dan Mac normal lagi?
            Kalau ketiganya ya, kunci aman dipakai di Mac ini.
            """)
    }
}
