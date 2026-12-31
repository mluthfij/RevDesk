using System.Globalization;
using TabMon.Core;

namespace TabMon.Cli;

public sealed class CliException(string message) : Exception(message);

/// <summary>Command-line options of tabmon-host (the same names as the Mac host where they mean the same).</summary>
public sealed class CliOptions
{
    public ushort Port { get; private set; } = ProtocolConstants.DefaultPort;
    public int Width { get; private set; } = ProtocolConstants.DefaultWidth;
    public int Height { get; private set; } = ProtocolConstants.DefaultHeight;
    public int Fps { get; private set; } = ProtocolConstants.DefaultFps;
    public int BitrateKbps { get; private set; } = ProtocolConstants.DefaultBitrateKbps;
    public string? Pin { get; private set; }
    public bool RemoteMode { get; private set; }
    public TunnelMode TunnelMode { get; private set; } = new TunnelMode.Off();
    public ushort? TunnelPort { get; private set; }
    public string? Name { get; private set; }
    public bool TestPattern { get; private set; }
    public bool InputEnabled { get; private set; } = true;
    public bool SystemAudioEnabled { get; private set; } = true;
    public bool MicEnabled { get; private set; }
    public string? MicDeviceId { get; private set; }
    public string? Display { get; private set; }
    public bool ListDisplays { get; private set; }
    public bool Bonjour { get; private set; } = true;
    public bool Pairing { get; private set; } = true;
    public string? PairingFile { get; private set; }
    public bool Verbose { get; private set; }
    public bool DevPlatform { get; private set; }
    public string? SelftestOutput { get; private set; }
    public string? SelftestCapture { get; private set; }
    public bool SelftestBonjour { get; private set; }
    public bool SelftestInput { get; private set; }
    public bool SelftestAudio { get; private set; }
    public bool Help { get; private set; }

    public const string Usage = """
        tabmon-host — jadikan tablet Android/iPad layar kedua PC ini lewat Wi-Fi

        Pemakaian: tabmon-host [opsi]

          --port N             port TCP kontrol (default 47910)
          --width N --height N resolusi video ke tablet (default 1280x800, sama dengan panel SM-T285)
          --fps 15|30|60       fps default bila tablet tidak meminta (default 60; 30 pada --remote/--tunnel-url)
          --bitrate KBPS       bitrate default 500–6000 (default 2500; 1000 pada --remote/--tunnel-url)
          --pin NNNNNN         PIN tetap 6 digit (default: acak setiap start; dilarang saat tunnel aktif)
          --secret TEKS        kunci pairing >= 12 karakter (atau set env TABMON_SECRET agar tidak tampil di daftar proses)
          --remote             optimasi lintas jaringan/VPN (timeout 12 dtk, rate limit ketat, default 30 fps / 1000 kbps)
          --tunnel             jalankan Cloudflare Quick Tunnel (wss:// ke 127.0.0.1:<tunnel-port>; tetap jika tunnel-relay.json tersedia)
          --tunnel-name NAME   jalankan Cloudflare Named Tunnel dari ~/.cloudflared/config.yml
          --tunnel-token-env   jalankan Cloudflare Named Tunnel memakai env CLOUDFLARED_TUNNEL_TOKEN
          --tunnel-url URL     URL wss:// dari cloudflared yang dijalankan terpisah (diteruskan ke 127.0.0.1:<tunnel-port>)
          --tunnel-port N      port WebSocket loopback untuk cloudflared (default: port + 1)
          --name TEKS          nama Bonjour (default: "TabMon @ <nama PC>")
          --no-bonjour         jangan umumkan host lewat Bonjour (tablet memakai alamat IP)
          --no-pairing         jangan ingat tablet: PIN setiap kali
          --pairing-file F     simpan tablet yang diingat di F (default: %APPDATA%\TabMon\paired-devices.json)
          --no-input           tablet hanya menampilkan layar; sentuhan tidak mengontrol PC
          --no-audio           nonaktifkan streaming audio sistem ke tablet
          --mic                minta mikrofon tablet dan kirim ke virtual audio cable (mis. VB-CABLE Input)
          --mic-device ID      ID perangkat output Windows untuk mikrofon tablet
          --display PILIHAN    primary | auto-extend | \\.\DISPLAYn (default: primary)
          --list-displays      tampilkan daftar monitor dan status virtual display driver, lalu keluar
          --test-pattern       kirim pola bergerak sintetis (tanpa rekam layar): uji Wi-Fi, decoder dan latensi tablet
          --dev                pakai platform pengembangan (encoder ffmpeg, tanpa rekam layar) juga di Windows
          --selftest-encode F  encode frame sintetis ke file Annex-B F (cek encoder), lalu keluar
          --selftest-capture F rekam monitor utama 5 detik, encode ke F dan simpan frame pertama ke F.nv12 (Windows), lalu keluar
          --selftest-bonjour   umumkan layanan uji lewat DNS-SD Windows dan tunggu konfirmasinya, lalu keluar
          --selftest-input     periksa ABI SendInput dan koordinat layar virtual (Windows), lalu keluar
          --selftest-audio     periksa perangkat audio dan WASAPI loopback (Windows), lalu keluar
          --verbose            log debug
          --help
        """;

    public static CliOptions Parse(IReadOnlyList<string> arguments)
    {
        var options = new CliOptions();
        var fpsExplicit = false;
        var bitrateExplicit = false;
        var index = 0;

        string Value(string flag) => index < arguments.Count ? arguments[index++] : throw new CliException($"{flag} butuh nilai");

        int Integer(string flag, int min, int max)
        {
            var raw = Value(flag);
            if (!int.TryParse(raw, NumberStyles.None, CultureInfo.InvariantCulture, out var number) || number < min || number > max)
            {
                throw new CliException($"{flag} harus {min}…{max}, bukan {raw}");
            }
            return number;
        }

        while (index < arguments.Count)
        {
            var argument = arguments[index++];
            switch (argument)
            {
                case "--port":
                    options.Port = (ushort)Integer(argument, 1_024, 65_535);
                    break;
                case "--width":
                    options.Width = Integer(argument, ProtocolConstants.MinWidth, ProtocolConstants.MaxWidth);
                    break;
                case "--height":
                    options.Height = Integer(argument, ProtocolConstants.MinHeight, ProtocolConstants.MaxHeight);
                    break;
                case "--fps":
                    options.Fps = Integer(argument, 15, 60);
                    if (!ProtocolConstants.ValidFps.Contains(options.Fps)) throw new CliException("--fps harus 15, 30, atau 60");
                    fpsExplicit = true;
                    break;
                case "--bitrate":
                    options.BitrateKbps = Integer(argument, ProtocolConstants.MinBitrateKbps, ProtocolConstants.MaxBitrateKbps);
                    bitrateExplicit = true;
                    break;
                case "--pin":
                    var pin = Value(argument);
                    if (!PairingCrypto.IsValidPin(pin)) throw new CliException("--pin harus tepat 6 digit angka");
                    options.Pin = pin;
                    break;
                case "--secret":
                    var secret = Value(argument);
                    if (!PairingCrypto.IsValidSecret(secret))
                    {
                        throw new CliException("--secret harus PIN 6 digit atau passphrase 12–128 karakter tanpa karakter kontrol");
                    }
                    options.Pin = secret;
                    break;
                case "--remote":
                    options.RemoteMode = true;
                    break;
                case "--tunnel":
                    options.TunnelMode = new TunnelMode.Quick();
                    break;
                case "--tunnel-name":
                    options.TunnelMode = new TunnelMode.NamedConfig(Value(argument));
                    break;
                case "--tunnel-token-env":
                    options.TunnelMode = new TunnelMode.NamedToken();
                    break;
                case "--tunnel-url":
                    var endpoint = TunnelConfig.ParseTunnelUrl(Value(argument)) ?? throw new CliException("--tunnel-url harus URL wss:// yang valid");
                    options.TunnelMode = new TunnelMode.Manual(endpoint.UrlString);
                    break;
                case "--tunnel-port":
                    options.TunnelPort = (ushort)Integer(argument, 1_024, 65_535);
                    break;
                case "--name":
                    options.Name = Value(argument);
                    break;
                case "--no-bonjour":
                    options.Bonjour = false;
                    break;
                case "--no-pairing":
                    options.Pairing = false;
                    break;
                case "--pairing-file":
                    options.PairingFile = Value(argument);
                    break;
                case "--no-input":
                    options.InputEnabled = false;
                    break;
                case "--no-audio":
                    options.SystemAudioEnabled = false;
                    break;
                case "--mic":
                    options.MicEnabled = true;
                    break;
                case "--mic-device":
                    options.MicDeviceId = Value(argument);
                    options.MicEnabled = true;
                    break;
                case "--display":
                    options.Display = Value(argument);
                    break;
                case "--list-displays":
                    options.ListDisplays = true;
                    break;
                case "--test-pattern":
                    options.TestPattern = true;
                    break;
                case "--dev":
                    options.DevPlatform = true;
                    break;
                case "--selftest-encode":
                    options.SelftestOutput = Value(argument);
                    break;
                case "--selftest-capture":
                    options.SelftestCapture = Value(argument);
                    break;
                case "--selftest-bonjour":
                    options.SelftestBonjour = true;
                    break;
                case "--selftest-input":
                    options.SelftestInput = true;
                    break;
                case "--selftest-audio":
                    options.SelftestAudio = true;
                    break;
                case "--verbose":
                    options.Verbose = true;
                    break;
                case "--help" or "-h":
                    options.Help = true;
                    break;
                default:
                    throw new CliException($"opsi tidak dikenal: {argument}");
            }
        }

        if (!options.TunnelMode.IsOff)
        {
            options.RemoteMode = true;
            if (options.Pin is { } explicitPin && PairingCrypto.IsValidPin(explicitPin))
            {
                throw new CliException("--pin 6 digit tidak boleh dipakai bersama tunnel; gunakan --secret / TABMON_SECRET >= 12 karakter atau biarkan dibuat otomatis.");
            }
            if ((options.TunnelPort ?? TunnelConfig.DefaultTunnelPort(options.Port)) == options.Port)
            {
                throw new CliException("--tunnel-port harus berbeda dari --port kontrol");
            }
        }
        if (options.RemoteMode)
        {
            if (!fpsExplicit) options.Fps = 30;
            if (!bitrateExplicit) options.BitrateKbps = 1_000;
        }
        if (options.Width % 2 != 0 || options.Height % 2 != 0) throw new CliException("--width/--height harus genap");
        return options;
    }
}
