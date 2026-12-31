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
        revdesk-host — use an Android tablet (SM-T285) as a second MacBook screen over Wi-Fi

        Usage: revdesk-host [options]

          --port N             TCP control port (default \(ProtocolConstants.defaultPort))
          --width N --height N virtual display resolution (default 1280x800, matching the SM-T285)
          --fps 15|30|60       frame rate if the tablet does not request one (default 60; 30 with --remote/--tunnel)
          --bitrate KBPS       bitrate from 500 to 12000 kbps (default 2500; 1000 with --remote/--tunnel)
          --remote-access      allow paired tablets to access Mac Home files and Terminal (File & Terminal page)
          --remote-root DIR    root folder shown in the tablet file manager (default: Home; for testing)
          --no-clipboard       disable copying text from the tablet to the Mac clipboard
          --mirror             mirror the Mac screen automatically, without choosing Extend or Share in macOS
          --hidpi              Retina mode: looks like width/2 x height/2, with larger, sharper text
          --grace-seconds N    release the virtual display N seconds after disconnect (default: keep it while the host is running)
          --pin NNNNNN         fixed 6-digit PIN (default: random on each start; unavailable in tunnel mode)
          --secret TEXT        pairing key of at least 12 characters (set REVDESK_SECRET to keep it out of the process list)
          --remote             optimize for VPN and cross-network access (12 s timeout, strict rate limit, default 30 fps / 1000 kbps)
          --tunnel             run a Cloudflare Quick Tunnel (trycloudflare.com, wss:// to 127.0.0.1:<tunnel-port>)
          --tunnel-name NAME   run a Cloudflare Named Tunnel from ~/.cloudflared/config.yml
          --tunnel-token-env   run a Cloudflare Named Tunnel using CLOUDFLARED_TUNNEL_TOKEN
          --tunnel-port N      local loopback WebSocket port for cloudflared (default: port + 1)
          --tunnel-url URL     show a wss:// URL for a separately managed cloudflared process
          --usb                enable the USB cable bridge (adb reverse tcp:<port> tcp:<port>)
          --usb-serial SERIAL  select an adb device by serial number if multiple devices are connected
          --name TEXT          Bonjour service name (default: "RevDesk @ <Mac name>")
          --no-input           show the display on the tablet without touch control
          --mic                request the tablet microphone and route it to 'RevDesk Mic' (requires driver)
          --verbose            enable debug logging
          --test-pattern       send a synthetic moving pattern (no virtual display or screen recording):
                               test Wi-Fi, decoding and tablet latency
          --probe-display      test only the virtual display and exit (--probe-seconds N, default 60)
          --selftest-encode F  encode synthetic frames to Annex B file F to test the encoder, then exit
          --lock-test          test the Mac keyboard and trackpad lock without a tablet for up to \(LockTest.maxSeconds) seconds
                               (--lock-seconds N, default \(LockTest.defaultSeconds)); unlock with Ctrl+C or 5 quick clicks
          --help
        """

    static func parse(_ arguments: [String]) throws -> CLIOptions {
        var options = CLIOptions()
        var fpsExplicit = false
        var bitrateExplicit = false
        var iterator = arguments.dropFirst().makeIterator()

        func value(_ flag: String) throws -> String {
            guard let next = iterator.next() else { throw CLIError("\(flag) requires a value") }
            return next
        }
        func integer(_ flag: String, _ range: ClosedRange<Int>) throws -> Int {
            let raw = try value(flag)
            guard let number = Int(raw), range.contains(number) else { throw CLIError("\(flag) must be in the range \(range.lowerBound)…\(range.upperBound) (got \(raw))") }
            return number
        }

        while let argument = iterator.next() {
            switch argument {
            case "--port": options.port = UInt16(try integer(argument, 1_024...65_535))
            case "--width": options.width = try integer(argument, ProtocolConstants.widthRange)
            case "--height": options.height = try integer(argument, ProtocolConstants.heightRange)
            case "--fps":
                options.fps = try integer(argument, 15...60)
                guard ProtocolConstants.validFps.contains(options.fps) else { throw CLIError("--fps must be 15, 30, or 60") }
                fpsExplicit = true
            case "--bitrate":
                options.bitrateKbps = try integer(argument, ProtocolConstants.bitrateRangeKbps)
                bitrateExplicit = true
            case "--grace-seconds": options.graceSeconds = try integer(argument, -1...86_400)
            case "--pin":
                let pin = try value(argument)
                guard PairingCrypto.isValidPin(pin) else { throw CLIError("--pin must be exactly 6 digits") }
                options.pin = pin
            case "--secret":
                let secret = try value(argument)
                guard PairingCrypto.isValidSecret(secret) else {
                    throw CLIError("--secret must be a 6-digit PIN or a 12–128 character passphrase without control characters")
                }
                options.pin = secret
            case "--remote":
                options.remoteMode = true
            case "--tunnel":
                guard options.tunnelMode == .off else { throw CLIError("Select only one tunnel mode") }
                options.tunnelMode = .quick
            case "--tunnel-name":
                guard options.tunnelMode == .off else { throw CLIError("Select only one tunnel mode") }
                options.tunnelMode = .namedConfig(name: try value(argument))
            case "--tunnel-token-env":
                guard options.tunnelMode == .off else { throw CLIError("Select only one tunnel mode") }
                options.tunnelMode = .namedToken
            case "--tunnel-port":
                options.tunnelPort = UInt16(try integer(argument, 1_024...65_535))
            case "--tunnel-url":
                let raw = try value(argument)
                guard let endpoint = TunnelConfig.parseTunnelUrl(raw) else {
                    throw CLIError("--tunnel-url must be a valid wss:// URL")
                }
                guard options.tunnelMode == .off else { throw CLIError("Select only one tunnel mode") }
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
                throw CLIError("Unknown option: \(argument)")
            }
        }
        if options.tunnelMode != .off {
            options.remoteMode = true
            if let explicitPin = options.pin, PairingCrypto.isValidPin(explicitPin) {
                throw CLIError("A 6-digit --pin is unavailable in tunnel mode. Use --secret or REVDESK_SECRET with at least 12 characters, or let RevDesk generate a passphrase.")
            }
            let resolvedWsPort = options.tunnelPort ?? TunnelConfig.defaultTunnelPort(for: options.port)
            guard resolvedWsPort != options.port else {
                throw CLIError("--tunnel-port must differ from the control --port")
            }
        }
        if options.remoteMode {
            if !fpsExplicit { options.fps = 30 }
            if !bitrateExplicit { options.bitrateKbps = 1_000 }
        }
        guard options.width % 2 == 0, options.height % 2 == 0 else { throw CLIError("--width and --height must be even") }
        if options.hiDPI, options.width % 4 != 0 || options.height % 4 != 0 {
            throw CLIError("--hidpi requires width and height to be multiples of 4")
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
            Log.info("Virtual display created: displayID=\(displayID). If macOS asks how to use 'RevDesk SM-T285', choose Extend or Share entire screen.")
            var mirrored = false
            manager.waitUntilOnline(onReminder: { Log.info("Waiting for Extend or Share entire screen in macOS…") },
                                    whileOffline: {
                guard options.mirror, !mirrored else { return }
                mirrored = manager.mirrorMac()
                if mirrored { Log.info("Automatic mirroring applied.") }
            }) { online in
                guard online else { return }
                manager.reconcile(firstLook: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    Log.info("Online. \(manager.describe(manager.reconcile(firstLook: false)))")
                    manager.stop()
                    Log.info("Virtual display released.")
                    exit(0)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + options.probeSeconds) {
                Log.warn("Display still unused after \(Int(options.probeSeconds)) seconds. Choose Extend or Share entire screen in macOS.")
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
                ? "Error: REVDESK_SECRET must be a 12–128 character passphrase for tunnel mode.\n"
                : "Error: REVDESK_SECRET must be a 6-digit PIN or a 12–128 character passphrase without control characters.\n",
            stderr)
        exit(64)
    }
    resolvedSecret = envSecret
} else {
    resolvedSecret = nil
}
let tunnelToken = ProcessInfo.processInfo.environment["CLOUDFLARED_TUNNEL_TOKEN"]
if case .namedToken = options.tunnelMode, (tunnelToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    fputs("Error: set CLOUDFLARED_TUNNEL_TOKEN to use --tunnel-token-env.\n", stderr)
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
    Log.warn("--mic: the 'RevDesk Mic' driver is missing. Install it from the RevDesk menu or from mac-host/Drivers/RevDeskMic.")
}
let session = HostSession(config: hostConfig)

let touchLine: String
if !options.inputEnabled {
    touchLine = "off (--no-input): the tablet shows the display only"
} else if options.testPattern {
    touchLine = "test mode: tablet input is logged only"
} else if InputInjector.isPermitted {
    touchLine = "ready: tap to click, hold to right-click, two fingers to scroll"
} else {
    touchLine = "Accessibility permission required for this terminal app (requested when the tablet connects)"
}

let addresses = NetworkInfo.lanAddresses()
let vpnAddresses = NetworkInfo.vpnAddresses()
let vpnLine = vpnAddresses.isEmpty
    ? "(no active VPN/ZeroTier/WireGuard)"
    : vpnAddresses.map { "\($0.isIPv6 ? "[\($0.address)]" : $0.address) (\($0.name))" }.joined(separator: ", ")
let tunnelLine: String
switch options.tunnelMode {
case .off: tunnelLine = "(off)"
case .quick:
    tunnelLine = tunnelRelay.map { "\($0.url) (fixed relay) -> Cloudflare Quick Tunnel -> 127.0.0.1:\(resolvedTunnelPort ?? 0)" }
        ?? "Cloudflare Quick Tunnel -> 127.0.0.1:\(resolvedTunnelPort ?? 0) (prints the URL when ready)"
case .namedToken: tunnelLine = "Cloudflare Named Tunnel (token env) -> 127.0.0.1:\(resolvedTunnelPort ?? 0)"
case .namedConfig(let name): tunnelLine = "Cloudflare Named Tunnel '\(name)' -> 127.0.0.1:\(resolvedTunnelPort ?? 0)"
case .manual(let url): tunnelLine = "\(url) -> 127.0.0.1:\(resolvedTunnelPort ?? 0)"
}
let usbLine = options.usbEnabled
    ? "on (adb reverse tcp:\(options.port) -> 127.0.0.1:\(options.port)\(options.usbSerial.map { ", serial \($0)" } ?? ""))"
    : "(off)"
let pairingLine = isCustomPassphrase ? "(custom passphrase from --secret/REVDESK_SECRET)" : pin
let securityLine = tunnelActive
    ? "Cloudflare TLS encrypts the WSS tunnel. Direct LAN traffic remains unencrypted."
    : "RevDesk sends video/audio\(options.inputEnabled ? " and touch input" : "") without encryption. Use ZeroTier, WireGuard, or a tunnel outside the LAN."
print("""

    ┌─ RevDesk host (protocol v\(ProtocolConstants.version)) — SM-T285 second display over Wi-Fi
    │  LAN address: \(addresses.isEmpty ? "(no active LAN network)" : addresses.map { "\($0.address) (\($0.name))" }.joined(separator: ", "))
    │  VPN address : \(vpnLine)
    │  Tunnel WSS : \(tunnelLine)
    │  USB cable  : \(usbLine)
    │  Port       : \(options.port)   Bonjour: "\(serviceName)"
    │  Mode       : \(tunnelActive ? "TUNNEL WSS / WAN (TCP-only, 12 s timeout, strict rate limit)" : (options.remoteMode ? "REMOTE / WAN (12 s timeout, strict rate limit)" : "LAN"))
    │  Pairing    : \(pairingLine)
    │  Display    : \(options.testPattern ? "TEST PATTERN " : "")\(options.width)x\(options.height)\(options.hiDPI ? " HiDPI" : "") @ 60 Hz, default \(options.fps) fps / \(options.bitrateKbps) kbps
    │  Touch      : \(touchLine)
    │  Keamanan   : \(securityLine)
    │  Permissions: Screen Recording + Local Network\(options.inputEnabled ? " + Accessibility" : "") for this terminal app.
    └─ Press Ctrl+C to stop.

    """)
if NetworkInfo.isAwdlActive {
    Log.info("Latency tip: AWDL (AirDrop/Handoff) is active and may cause periodic Wi-Fi lag. "
        + "Temporarily disable it with sudo ifconfig awdl0 down. AirDrop re-enables it automatically.")
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
var signalSources = [DispatchSourceSignal]()
for signalNumber in [SIGINT, SIGTERM] {
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler {
        Log.info("Stopping…")
        session.shutdown {
            Log.info("Virtual display released.")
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
        Log.error("Failed to start: \(error.localizedDescription)")
        exit(1)
    }
}
dispatchMain()
