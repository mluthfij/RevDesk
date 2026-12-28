import CoreGraphics
import Foundation
import RevDeskCore
import RevDeskHostLib

struct CLIOptions {
    var port = ProtocolConstants.defaultPort
    var width = ProtocolConstants.defaultWidth
    var height = ProtocolConstants.defaultHeight
    var fps = ProtocolConstants.defaultFps
    var bitrateKbps = ProtocolConstants.defaultBitrateKbps
    var graceSeconds = -1
    var pin: String?
    var hiDPI = false
    var mirror = false
    var remoteAccess = false
    var remoteRoot: String?
    var clipboard = true
    var verbose = false
    var name: String?
    var testPattern = false
    var inputEnabled = true
    var micEnabled = false
    var remoteMode = false
    var tunnelMode: TunnelMode = .off
    var tunnelPort: UInt16?
    var tunnelUrl: String?
    var usbEnabled = false
    var usbSerial: String?
    var probeDisplay = false
    var probeSeconds = 60.0
    var selftestOutput: String?
    var lockTest = false
    var lockTestSeconds = LockTest.defaultSeconds

    static let usage = """
        revdesk-host — jadikan tablet Android (SM-T285) layar kedua MacBook lewat Wi-Fi

        Pemakaian: revdesk-host [opsi]

          --port N             port TCP kontrol (default \(ProtocolConstants.defaultPort))
          --width N --height N resolusi layar virtual (default 1280x800, sama dengan panel SM-T285)
          --fps 15|30|60       fps default bila tablet tidak meminta (default 60; 30 pada --remote/--tunnel)
          --bitrate KBPS       bitrate default 500–6000 (default 2500; 1000 pada --remote/--tunnel)
          --remote-access      izinkan tablet tersimpan membuka file Home & terminal Mac (halaman File & Terminal)
          --remote-root DIR    folder yang dilihat file manager tablet (default: Home; untuk uji)
          --no-clipboard       jangan taruh teks yang disalin di tablet ke clipboard Mac
          --mirror             tablet langsung menampilkan salinan layar Mac (tanpa memilih Extend/Share di macOS)
          --hidpi              mode Retina: tampilan "seperti" width/2 x height/2, teks lebih besar & tajam
          --grace-seconds N    lepas layar virtual N detik setelah tablet putus (default: tetap ada selama host jalan)
          --pin NNNNNN         PIN tetap 6 digit (default: acak setiap start; dilarang saat mode tunnel aktif)
          --secret TEKS        kunci pairing >= 12 karakter (atau set env REVDESK_SECRET agar tidak tampil di ps)
          --remote             optimasi lintas jaringan/VPN (timeout 12 dtk, rate limit ketat, default 30 fps / 1000 kbps)
          --tunnel             jalankan Cloudflare Quick Tunnel (trycloudflare.com, wss:// ke 127.0.0.1:<tunnel-port>)
          --tunnel-name NAMA   jalankan Cloudflare Named Tunnel dari ~/.cloudflared/config.yml
          --tunnel-token-env   jalankan Cloudflare Named Tunnel memakai env CLOUDFLARED_TUNNEL_TOKEN
          --tunnel-port N      port WebSocket loopback lokal untuk cloudflared (default: port + 1)
          --tunnel-url URL     tampilkan URL wss:// manual bila cloudflared dijalankan terpisah
          --usb                aktifkan jembatan kabel USB (adb reverse tcp:<port> tcp:<port>)
          --usb-serial SERIAL  pilih serial adb tertentu bila lebih dari 1 perangkat terhubung
          --name TEKS          nama Bonjour (default: "RevDesk @ <nama Mac>")
          --no-input           tablet hanya menampilkan layar; sentuhan tidak mengontrol Mac
          --mic                minta mic tablet dan putar ke input 'RevDesk Mic' (driver harus terpasang)
          --verbose            log debug
          --test-pattern       kirim pola bergerak sintetis (tanpa layar virtual, tanpa rekam layar):
                               uji Wi-Fi, decoder dan latensi tablet
          --probe-display      uji layar virtual saja, lalu keluar (--probe-seconds N, default 60)
          --selftest-encode F  encode frame sintetis ke file Annex-B F (cek encoder), lalu keluar
          --lock-test          uji kunci keyboard/trackpad Mac tanpa tablet, maks \(LockTest.maxSeconds) detik
                               (--lock-seconds N, default \(LockTest.defaultSeconds)); buka dengan Ctrl+C atau 5 klik cepat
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
            case "--tunnel":
                guard options.tunnelMode == .off else { throw CLIError("pilih satu mode tunnel saja") }
                options.tunnelMode = .quick
            case "--tunnel-name":
                guard options.tunnelMode == .off else { throw CLIError("pilih satu mode tunnel saja") }
                options.tunnelMode = .namedConfig(name: try value(argument))
            case "--tunnel-token-env":
                guard options.tunnelMode == .off else { throw CLIError("pilih satu mode tunnel saja") }
                options.tunnelMode = .namedToken
            case "--tunnel-port":
                options.tunnelPort = UInt16(try integer(argument, 1_024...65_535))
            case "--tunnel-url":
                let raw = try value(argument)
                guard let endpoint = TunnelConfig.parseTunnelUrl(raw) else {
                    throw CLIError("--tunnel-url harus URL wss:// yang valid")
                }
                guard options.tunnelMode == .off else { throw CLIError("pilih satu mode tunnel saja") }
                options.tunnelMode = .manual(url: endpoint.urlString)
                options.tunnelUrl = endpoint.urlString
            case "--usb":
                options.usbEnabled = true
            case "--usb-serial":
                options.usbSerial = try value(argument)
                options.usbEnabled = true
            case "--name": options.name = try value(argument)
            case "--hidpi": options.hiDPI = true
            case "--mirror": options.mirror = true
            case "--remote-access": options.remoteAccess = true
            case "--remote-root": options.remoteRoot = try value(argument)
            case "--no-clipboard": options.clipboard = false
            case "--verbose": options.verbose = true
            case "--test-pattern": options.testPattern = true
            case "--no-input": options.inputEnabled = false
            case "--mic": options.micEnabled = true
            case "--probe-display": options.probeDisplay = true
            case "--probe-seconds": options.probeSeconds = Double(try integer(argument, 1...600))
            case "--selftest-encode": options.selftestOutput = try value(argument)
            case "--lock-test": options.lockTest = true
            case "--lock-seconds":
                options.lockTestSeconds = try integer(argument, 5...LockTest.maxSeconds)
                options.lockTest = true
            case "--help", "-h":
                print(usage)
                exit(0)
            default:
                throw CLIError("opsi tidak dikenal: \(argument)")
            }
        }
        if options.tunnelMode != .off {
            options.remoteMode = true
            if let explicitPin = options.pin, PairingCrypto.isValidPin(explicitPin) {
                throw CLIError("--pin 6 digit tidak boleh dipakai bersama tunnel; gunakan --secret / REVDESK_SECRET >= 12 karakter atau biarkan dibuat otomatis.")
            }
            let resolvedWsPort = options.tunnelPort ?? TunnelConfig.defaultTunnelPort(for: options.port)
            guard resolvedWsPort != options.port else {
                throw CLIError("--tunnel-port harus berbeda dari --port kontrol")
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

if options.lockTest {
    LockTest.run(seconds: options.lockTestSeconds)
}

if options.probeDisplay {
    let manager = VirtualDisplayManager(
        name: "RevDesk SM-T285", width: options.width, height: options.height, refreshRate: 60, hiDPI: options.hiDPI)
    DispatchQueue.main.async {
        do {
            manager.rememberOwnModes()
            let displayID = try manager.start()
            Log.info("Layar virtual dibuat: displayID=\(displayID). Jika macOS bertanya cara memakai 'RevDesk SM-T285', pilih Extend/Perluas atau Share entire screen.")
            var mirrored = false
            manager.waitUntilOnline(onReminder: { Log.info("Masih menunggu pilihan Extend atau Share entire screen di macOS…") },
                                    whileOffline: {
                guard options.mirror, !mirrored else { return }
                mirrored = manager.mirrorMac()
                if mirrored { Log.info("Mirror otomatis diterapkan.") }
            }) { online in
                guard online else { return }
                manager.reconcile(firstLook: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    Log.info("Online. \(manager.describe(manager.reconcile(firstLook: false)))")
                    manager.stop()
                    Log.info("Layar virtual dilepas.")
                    exit(0)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + options.probeSeconds) {
                Log.warn("Layar belum dipakai setelah \(Int(options.probeSeconds)) detik (Extend atau Share entire screen belum dipilih di macOS).")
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

let envSecret = ProcessInfo.processInfo.environment["REVDESK_SECRET"]
let tunnelActive = options.tunnelMode != .off
let resolvedSecret: String?
if let cliPin = options.pin {
    resolvedSecret = cliPin
} else if let envSecret, !envSecret.isEmpty {
    let valid = tunnelActive ? TunnelConfig.isValidTunnelSecret(envSecret) : PairingCrypto.isValidSecret(envSecret)
    guard valid else {
        fputs(
            tunnelActive
                ? "Error: REVDESK_SECRET untuk tunnel harus passphrase 12–128 karakter (bukan PIN 6 digit)\n"
                : "Error: REVDESK_SECRET harus PIN 6 digit atau passphrase 12–128 karakter tanpa karakter kontrol\n",
            stderr)
        exit(64)
    }
    resolvedSecret = envSecret
} else {
    resolvedSecret = nil
}
let tunnelToken = ProcessInfo.processInfo.environment["CLOUDFLARED_TUNNEL_TOKEN"]
if case .namedToken = options.tunnelMode, (tunnelToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    fputs("Error: CLOUDFLARED_TUNNEL_TOKEN belum diisi untuk --tunnel-token-env\n", stderr)
    exit(64)
}
let autoGeneratedTunnelSecret = tunnelActive && resolvedSecret == nil
let pin = resolvedSecret ?? (tunnelActive ? TunnelConfig.generateTunnelPassphrase() : PairingCrypto.generatePin6())
let isCustomPassphrase = !PairingCrypto.isValidPin(pin) && !autoGeneratedTunnelSecret
let resolvedTunnelPort = tunnelActive ? (options.tunnelPort ?? TunnelConfig.defaultTunnelPort(for: options.port)) : nil
let serviceName = options.name ?? "RevDesk @ \(Host.current().localizedName ?? "Mac")"
var hostConfig = HostConfiguration(
    port: options.port, width: options.width, height: options.height, defaultFps: options.fps,
    defaultBitrateKbps: options.bitrateKbps, graceSeconds: options.graceSeconds, pin: pin,
    hiDPI: options.hiDPI, serviceName: serviceName, testPattern: options.testPattern,
    inputEnabled: options.inputEnabled, remoteMode: options.remoteMode,
    tunnelMode: options.tunnelMode, tunnelPort: resolvedTunnelPort, tunnelToken: tunnelToken,
    usbEnabled: options.usbEnabled, usbSerial: options.usbSerial)
// Remembered tablets are shared with RevDesk.app (~/Library/Application Support/RevDesk).
hostConfig.pairedDevices = PairedDeviceStore(url: PairedDeviceStore.defaultURL())
// A fixed relay address in front of the Quick Tunnel (cloudflare-relay/deploy.sh), shared with RevDesk.app.
let tunnelRelay = options.tunnelMode == .quick ? TunnelRelayConfig.load() : nil
hostConfig.tunnelRelay = tunnelRelay
hostConfig.micEnabled = options.micEnabled
hostConfig.mirrorByDefault = options.mirror
hostConfig.remoteAccessEnabled = options.remoteAccess
hostConfig.clipboardFromTabletEnabled = options.clipboard
hostConfig.remoteRoot = options.remoteRoot.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
if options.micEnabled && MicDriver.device(uid: MicDriver.feedUID) == nil {
    Log.warn("--mic: driver 'RevDesk Mic' belum terpasang (pasang dari menu RevDesk, atau mac-host/Drivers/RevDeskMic).")
}
let session = HostSession(config: hostConfig)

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
let tunnelLine: String
switch options.tunnelMode {
case .off: tunnelLine = "(mati)"
case .quick:
    tunnelLine = tunnelRelay.map { "\($0.url) (relay tetap) -> Cloudflare Quick Tunnel -> 127.0.0.1:\(resolvedTunnelPort ?? 0)" }
        ?? "Cloudflare Quick Tunnel -> 127.0.0.1:\(resolvedTunnelPort ?? 0) (URL dicetak saat siap)"
case .namedToken: tunnelLine = "Cloudflare Named Tunnel (token env) -> 127.0.0.1:\(resolvedTunnelPort ?? 0)"
case .namedConfig(let name): tunnelLine = "Cloudflare Named Tunnel '\(name)' -> 127.0.0.1:\(resolvedTunnelPort ?? 0)"
case .manual(let url): tunnelLine = "\(url) -> 127.0.0.1:\(resolvedTunnelPort ?? 0)"
}
let usbLine = options.usbEnabled
    ? "aktif (adb reverse tcp:\(options.port) -> 127.0.0.1:\(options.port)\(options.usbSerial.map { ", serial \($0)" } ?? ""))"
    : "(mati)"
let pairingLine = isCustomPassphrase ? "(passphrase kustom dari --secret/REVDESK_SECRET)" : pin
let securityLine = tunnelActive
    ? "jalur tunnel WSS dienkripsi TLS Cloudflare; LAN langsung tetap tanpa enkripsi."
    : "video/audio\(options.inputEnabled ? " dan sentuhan" : "") tidak dienkripsi oleh RevDesk — wajib lewat ZeroTier/WireGuard/tunnel saat di luar LAN."
print("""

    ┌─ RevDesk host (protokol v\(ProtocolConstants.version)) — layar kedua SM-T285 lewat Wi-Fi
    │  Alamat LAN : \(addresses.isEmpty ? "(tidak ada jaringan LAN aktif)" : addresses.map { "\($0.address) (\($0.name))" }.joined(separator: ", "))
    │  Alamat VPN : \(vpnLine)
    │  Tunnel WSS : \(tunnelLine)
    │  Kabel USB  : \(usbLine)
    │  Port       : \(options.port)   Bonjour: "\(serviceName)"
    │  Mode       : \(tunnelActive ? "TUNNEL WSS / WAN (TCP-only, timeout 12 dtk, rate limit ketat)" : (options.remoteMode ? "REMOTE / WAN (timeout 12 dtk, rate limit ketat)" : "LAN"))
    │  Pairing    : \(pairingLine)
    │  Layar      : \(options.testPattern ? "TEST PATTERN " : "")\(options.width)x\(options.height)\(options.hiDPI ? " HiDPI" : "") @ 60 Hz, default \(options.fps) fps / \(options.bitrateKbps) kbps
    │  Sentuhan   : \(touchLine)
    │  Keamanan   : \(securityLine)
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
