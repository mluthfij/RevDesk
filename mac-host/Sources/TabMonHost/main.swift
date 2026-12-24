import CoreGraphics
import Foundation
import TabMonCore
import TabMonHostLib

struct CLIOptions {
    var port = ProtocolConstants.defaultPort
    var width = ProtocolConstants.defaultWidth
    var height = ProtocolConstants.defaultHeight
    var fps = ProtocolConstants.defaultFps
    var bitrateKbps = ProtocolConstants.defaultBitrateKbps
    var graceSeconds = -1
    var pin: String?
    var hiDPI = false
    var verbose = false
    var name: String?
    var testPattern = false
    var inputEnabled = true
    var remoteMode = false
    var probeDisplay = false
    var probeSeconds = 60.0
    var selftestOutput: String?

    static let usage = """
        tabmon-host — jadikan tablet Android (SM-T285) layar kedua MacBook lewat Wi-Fi

        Pemakaian: tabmon-host [opsi]

          --port N             port TCP kontrol (default \(ProtocolConstants.defaultPort))
          --width N --height N resolusi layar virtual (default 1280x800, sama dengan panel SM-T285)
          --fps 15|30|60       fps default bila tablet tidak meminta (default 60; 30 pada --remote)
          --bitrate KBPS       bitrate default 500–6000 (default 2500; 1000 pada --remote)
          --hidpi              mode Retina: tampilan "seperti" width/2 x height/2, teks lebih besar & tajam
          --grace-seconds N    lepas layar virtual N detik setelah tablet putus (default: tetap ada selama host jalan)
          --pin NNNNNN         PIN tetap 6 digit (default: acak setiap start)
          --secret TEKS        kunci pairing >= 12 karakter (atau set env TABMON_SECRET agar tidak tampil di ps)
          --remote             optimasi lintas jaringan/VPN (timeout 12 dtk, rate limit ketat, default 30 fps / 1000 kbps)
          --name TEKS          nama Bonjour (default: "TabMon @ <nama Mac>")
          --no-input           tablet hanya menampilkan layar; sentuhan tidak mengontrol Mac
          --verbose            log debug
          --test-pattern       kirim pola bergerak sintetis (tanpa layar virtual, tanpa rekam layar):
                               uji Wi-Fi, decoder dan latensi tablet
          --probe-display      uji layar virtual saja, lalu keluar (--probe-seconds N, default 60)
          --selftest-encode F  encode frame sintetis ke file Annex-B F (cek encoder), lalu keluar
          --help
        """

    static func parse(_ arguments: [String]) throws -> CLIOptions {
        var options = CLIOptions()
        var fpsExplicit = false
        var bitrateExplicit = false
        var iterator = arguments.dropFirst().makeIterator()

        func value(_ flag: String) throws -> String {
            guard let next = iterator.next() else { throw CLIError("\(flag) butuh nilai") }
            return next
        }
        func integer(_ flag: String, _ range: ClosedRange<Int>) throws -> Int {
            let raw = try value(flag)
            guard let number = Int(raw), range.contains(number) else { throw CLIError("\(flag) harus \(range.lowerBound)…\(range.upperBound), bukan \(raw)") }
            return number
        }

        while let argument = iterator.next() {
            switch argument {
            case "--port": options.port = UInt16(try integer(argument, 1_024...65_535))
            case "--width": options.width = try integer(argument, ProtocolConstants.widthRange)
            case "--height": options.height = try integer(argument, ProtocolConstants.heightRange)
            case "--fps":
                options.fps = try integer(argument, 15...60)
                guard ProtocolConstants.validFps.contains(options.fps) else { throw CLIError("--fps harus 15, 30, atau 60") }
                fpsExplicit = true
            case "--bitrate":
                options.bitrateKbps = try integer(argument, ProtocolConstants.bitrateRangeKbps)
                bitrateExplicit = true
            case "--grace-seconds": options.graceSeconds = try integer(argument, -1...86_400)
            case "--pin":
                let pin = try value(argument)
                guard PairingCrypto.isValidPin(pin) else { throw CLIError("--pin harus tepat 6 digit angka") }
                options.pin = pin
            case "--secret":
                let secret = try value(argument)
                guard PairingCrypto.isValidSecret(secret) else {
                    throw CLIError("--secret harus PIN 6 digit atau passphrase 12–128 karakter tanpa karakter kontrol")
                }
                options.pin = secret
            case "--remote":
                options.remoteMode = true
            case "--name": options.name = try value(argument)
            case "--hidpi": options.hiDPI = true
            case "--verbose": options.verbose = true
            case "--test-pattern": options.testPattern = true
            case "--no-input": options.inputEnabled = false
            case "--probe-display": options.probeDisplay = true
            case "--probe-seconds": options.probeSeconds = Double(try integer(argument, 1...600))
            case "--selftest-encode": options.selftestOutput = try value(argument)
            case "--help", "-h":
                print(usage)
                exit(0)
            default:
                throw CLIError("opsi tidak dikenal: \(argument)")
            }
        }
        if options.remoteMode {
            if !fpsExplicit { options.fps = 30 }
            if !bitrateExplicit { options.bitrateKbps = 1_000 }
        }
        guard options.width % 2 == 0, options.height % 2 == 0 else { throw CLIError("--width/--height harus genap") }
        if options.hiDPI, options.width % 4 != 0 || options.height % 4 != 0 {
            throw CLIError("--hidpi butuh width/height kelipatan 4")
        }
        return options
    }
}

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Entry point

setvbuf(stdout, nil, _IOLBF, 0)  // the banner must show up at once even when piped to a file or tee
let options: CLIOptions
do {
    options = try CLIOptions.parse(CommandLine.arguments)
} catch {
    fputs("Error: \(error)\n\n\(CLIOptions.usage)\n", stderr)
    exit(64)
}
Log.verbose = options.verbose

if let output = options.selftestOutput {
    exit(EncoderSelfTest.run(outputPath: output, width: options.width, height: options.height, fps: options.fps))
}

if options.probeDisplay {
    let manager = VirtualDisplayManager(
        name: "TabMon SM-T285", width: options.width, height: options.height, refreshRate: 60, hiDPI: options.hiDPI)
    DispatchQueue.main.async {
        do {
            let displayID = try manager.start()
            Log.info("Layar virtual dibuat: displayID=\(displayID). Jika macOS bertanya cara memakai 'TabMon SM-T285', pilih Extend/Perluas.")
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
            DispatchQueue.main.asyncAfter(deadline: .now() + options.probeSeconds) {
                Log.warn("Layar belum online setelah \(Int(options.probeSeconds)) detik (Extend belum dipilih di macOS).")
                manager.stop()
                exit(2)
            }
        } catch {
            Log.error(error.localizedDescription)
            exit(1)
        }
    }
    dispatchMain()
}

// Screen Recording is mandatory (except for the synthetic test pattern); fail fast with
// instructions instead of streaming nothing.
guard options.testPattern || CGPreflightScreenCaptureAccess() else {
    _ = CGRequestScreenCaptureAccess()
    Log.error(ScreenCaptureError.permissionDenied.localizedDescription)
    exit(1)
}

let envSecret = ProcessInfo.processInfo.environment["TABMON_SECRET"]
let resolvedSecret: String?
if let cliPin = options.pin {
    resolvedSecret = cliPin
} else if let envSecret, !envSecret.isEmpty {
    guard PairingCrypto.isValidSecret(envSecret) else {
        fputs("Error: TABMON_SECRET harus PIN 6 digit atau passphrase 12–128 karakter tanpa karakter kontrol\n", stderr)
        exit(64)
    }
    resolvedSecret = envSecret
} else {
    resolvedSecret = nil
}
let pin = resolvedSecret ?? PairingCrypto.generatePin6()
let isCustomPassphrase = !PairingCrypto.isValidPin(pin)
let serviceName = options.name ?? "TabMon @ \(Host.current().localizedName ?? "Mac")"
let session = HostSession(config: HostConfiguration(
    port: options.port, width: options.width, height: options.height, defaultFps: options.fps,
    defaultBitrateKbps: options.bitrateKbps, graceSeconds: options.graceSeconds, pin: pin,
    hiDPI: options.hiDPI, serviceName: serviceName, testPattern: options.testPattern,
    inputEnabled: options.inputEnabled, remoteMode: options.remoteMode))

let touchLine: String
if !options.inputEnabled {
    touchLine = "mati (--no-input): tablet hanya menampilkan layar"
} else if options.testPattern {
    touchLine = "mode uji: gerakan tablet hanya dicatat di log"
} else if InputInjector.isPermitted {
    touchLine = "siap: ketuk = klik, tahan = klik kanan, dua jari = scroll"
} else {
    touchLine = "perlu izin Accessibility untuk aplikasi terminal ini (diminta saat tablet tersambung)"
}

let addresses = NetworkInfo.lanAddresses()
let vpnAddresses = NetworkInfo.vpnAddresses()
let vpnLine = vpnAddresses.isEmpty
    ? "(tidak ada VPN/ZeroTier/WireGuard aktif)"
    : vpnAddresses.map { "\($0.isIPv6 ? "[\($0.address)]" : $0.address) (\($0.name))" }.joined(separator: ", ")
print("""

    ┌─ TabMon host (protokol v\(ProtocolConstants.version)) — layar kedua SM-T285 lewat Wi-Fi
    │  Alamat LAN : \(addresses.isEmpty ? "(tidak ada jaringan LAN aktif)" : addresses.map { "\($0.address) (\($0.name))" }.joined(separator: ", "))
    │  Alamat VPN : \(vpnLine)
    │  Port       : \(options.port)   Bonjour: "\(serviceName)"
    │  Mode       : \(options.remoteMode ? "REMOTE / WAN (timeout 12 dtk, rate limit ketat)" : "LAN")
    │  Pairing    : \(isCustomPassphrase ? "(passphrase kustom dari --secret/TABMON_SECRET)" : pin)
    │  Layar      : \(options.testPattern ? "TEST PATTERN " : "")\(options.width)x\(options.height)\(options.hiDPI ? " HiDPI" : "") @ 60 Hz, default \(options.fps) fps / \(options.bitrateKbps) kbps
    │  Sentuhan   : \(touchLine)
    │  Keamanan   : video/audio\(options.inputEnabled ? " dan sentuhan" : "") tidak dienkripsi oleh TabMon — wajib lewat ZeroTier/WireGuard saat di luar LAN.
    │  Izin macOS : Screen Recording + Local Network\(options.inputEnabled ? " + Accessibility" : "") untuk aplikasi terminal ini.
    └─ Ctrl+C untuk berhenti.

    """)
if NetworkInfo.isAwdlActive {
    Log.info("Tip latensi: AWDL (AirDrop/Handoff) aktif dan bisa memicu lag Wi-Fi periodik. "
        + "Matikan sementara: sudo ifconfig awdl0 down (aktif lagi otomatis saat AirDrop dipakai).")
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
var signalSources = [DispatchSourceSignal]()
for signalNumber in [SIGINT, SIGTERM] {
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler {
        Log.info("Berhenti…")
        session.shutdown {
            Log.info("Layar virtual dilepas. Sampai jumpa.")
            exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }  // never hang on shutdown
    }
    source.resume()
    signalSources.append(source)
}

DispatchQueue.main.async {
    do {
        try session.start()
    } catch {
        Log.error("Gagal memulai: \(error.localizedDescription)")
        exit(1)
    }
}
dispatchMain()
