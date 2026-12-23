import CoreGraphics
import Foundation

// Temporary entry point: only diagnostics until the full CLI session lands.
let arguments = CommandLine.arguments

if let index = arguments.firstIndex(of: "--selftest-encode"), arguments.indices.contains(index + 1) {
    exit(EncoderSelfTest.run(outputPath: arguments[index + 1]))
}

guard arguments.contains("--probe-display") else {
    print("Pemakaian: tabmon-host --probe-display [--hidpi] [--probe-seconds N]")
    exit(64)
}

let probeSeconds = arguments.firstIndex(of: "--probe-seconds")
    .flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil } ?? 20

let manager = VirtualDisplayManager(
    name: "TabMon SM-T285", width: 1280, height: 800, refreshRate: 60, hiDPI: arguments.contains("--hidpi"))

DispatchQueue.main.async {
    do {
        let displayID = try manager.start()
        Log.info("Layar virtual dibuat: displayID=\(displayID). Jika macOS bertanya cara memakai layar 'TabMon SM-T285', pilih Extend/Perluas.")
        manager.waitUntilOnline(onReminder: { Log.info("Masih menunggu pilihan Extend di macOS…") }) { online in
            guard online else { return }
            if manager.ensureExtended() { Log.info("Mode mirror dibatalkan; layar dijadikan extended.") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                Log.info("Online. Mode: \(manager.describeCurrentMode()), mirror=\(CGDisplayIsInMirrorSet(displayID) != 0)")
                manager.stop()
                Log.info("Layar virtual dilepas.")
                exit(0)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + probeSeconds) {
            Log.warn("Layar belum online setelah \(Int(probeSeconds)) detik (belum dipilih Extend di macOS).")
            manager.stop()
            exit(2)
        }
    } catch {
        Log.error(error.localizedDescription)
        exit(1)
    }
}

dispatchMain()
