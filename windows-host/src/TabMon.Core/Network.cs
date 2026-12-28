using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.RegularExpressions;

namespace TabMon.Core;

/// <summary>Pure network-address normalization and classification shared by CLI, tray UI and tests.</summary>
public static class AddressClassifier
{
    public enum Kind
    {
        Lan,
        Vpn,
        Loopback,
        PublicAddr,
        Hostname,
    }

    private static readonly string[] VpnPrefixes = ["utun", "zt", "feth", "tun", "tap", "wg"];

    /// <summary>Trims whitespace and strips surrounding brackets from IPv6 literals ([fd00::1] → fd00::1).</summary>
    public static string NormalizeHost(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.StartsWith('[') && trimmed.EndsWith(']') && trimmed.Length > 2) return trimmed[1..^1];
        return trimmed;
    }

    public static bool IsPrivateOrOverlay(string rawHost)
    {
        var host = NormalizeHost(rawHost);
        return host.Length == 0 || Classify(null, host) != Kind.PublicAddr;
    }

    public static bool IsLoopbackHost(string rawHost)
    {
        var host = NormalizeHost(rawHost).ToLowerInvariant();
        if (host.Length == 0) return false;
        return host == "localhost" || Classify(null, host) == Kind.Loopback;
    }

    public static Kind Classify(string? interfaceName, string rawAddress)
    {
        var stripped = NormalizeHost(rawAddress);
        var percent = stripped.IndexOf('%', StringComparison.Ordinal);
        var address = percent >= 0 ? stripped[..percent] : stripped;

        if (interfaceName is not null && VpnPrefixes.Any(p => interfaceName.StartsWith(p, StringComparison.Ordinal))) return Kind.Vpn;

        if (ParseIPv4(address) is { } o)
        {
            if (o.A == 127) return Kind.Loopback;
            if (o.A == 100 && o.B is >= 64 and <= 127) return Kind.Vpn; // RFC 6598 CGNAT / overlay VPN range
            if (o.A == 10) return Kind.Lan;
            if (o.A == 172 && o.B is >= 16 and <= 31) return Kind.Lan;
            if (o.A == 192 && o.B == 168) return Kind.Lan;
            if (o.A == 169 && o.B == 254) return Kind.Lan; // link-local
            return Kind.PublicAddr;
        }

        if (ParseIPv6(address) is { } bytes)
        {
            if (bytes.Take(15).All(b => b == 0) && bytes[15] == 1) return Kind.Loopback;
            if ((bytes[0] & 0xFE) == 0xFC) return Kind.Vpn; // RFC 4193 ULA (fc00::/7)
            if (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80) return Kind.Lan; // fe80::/10 link-local
            return Kind.PublicAddr;
        }

        return Kind.Hostname;
    }

    /// <summary>Strict dotted-quad parsing (like inet_pton: no "1.2" or octal shorthands).</summary>
    public static (byte A, byte B, byte C, byte D)? ParseIPv4(string address)
    {
        var parts = address.Split('.');
        if (parts.Length != 4) return null;
        var octets = new byte[4];
        for (var i = 0; i < 4; i++)
        {
            var part = parts[i];
            if (part.Length is 0 or > 3 || !part.All(char.IsAsciiDigit)) return null;
            if (part.Length > 1 && part[0] == '0') return null;
            var value = int.Parse(part, CultureInfo.InvariantCulture);
            if (value > 255) return null;
            octets[i] = (byte)value;
        }
        return (octets[0], octets[1], octets[2], octets[3]);
    }

    private static byte[]? ParseIPv6(string address)
    {
        if (!address.Contains(':', StringComparison.Ordinal)) return null;
        if (!IPAddress.TryParse(address, out var ip) || ip.AddressFamily != AddressFamily.InterNetworkV6) return null;
        return ip.GetAddressBytes();
    }
}

/// <summary>Transport and auth-limiting thresholds tuned separately for local Wi-Fi and cross-network WAN.</summary>
public sealed record RemotePolicy(
    ulong StaleAfterNs, ulong HandshakeTimeoutNs, int MaxTcpInflightBytes, int MaxTcpAudioInflightBytes,
    int AuthMaxFailures, ulong AuthCooldownMs)
{
    public static RemotePolicy ForMode(bool remote) => remote
        ? new RemotePolicy(12_000_000_000, 20_000_000_000, 192 * 1_024, 208 * 1_024, 3, 120_000)
        // 8 s, not 4: busy Wi-Fi often stalls for a few seconds and recovers, and a session that waits
        // it out keeps the keys typed meanwhile instead of losing them in a reconnect.
        : new RemotePolicy(8_000_000_000, 10_000_000_000, 96 * 1_024, 112 * 1_024, 5, 30_000);

    /// <summary>Loopback TCP (adb reverse USB cable) drains fast enough for full 60 fps frames.</summary>
    public static RemotePolicy ForLoopbackTcp() => new(4_000_000_000, 10_000_000_000, 256 * 1_024, 272 * 1_024, 5, 30_000);
}

public abstract record TunnelMode
{
    public sealed record Off : TunnelMode;

    public sealed record Quick : TunnelMode;

    public sealed record NamedToken : TunnelMode;

    public sealed record NamedConfig(string Name) : TunnelMode;

    public sealed record Manual(string Url) : TunnelMode;

    public bool IsOff => this is Off;
}

public sealed record TunnelEndpoint(string Host, ushort Port, string Path, bool Secure)
{
    public string UrlString
    {
        get
        {
            var scheme = Secure ? "wss" : "ws";
            var hostText = Host.Contains(':', StringComparison.Ordinal) ? $"[{Host}]" : Host;
            var defaultPort = Secure ? 443 : 80;
            var portText = Port == defaultPort ? "" : $":{Port}";
            return $"{scheme}://{hostText}{portText}{Path}";
        }
    }
}

public static partial class TunnelConfig
{
    public const int MaxWebSocketMessageBytes = 2 * 1_024 * 1_024;
    public const ushort DefaultTunnelPortOffset = 1;
    private const string PassphraseAlphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";

    public static ushort DefaultTunnelPort(ushort controlPort) => controlPort == 65_535 ? (ushort)65_534 : (ushort)(controlPort + DefaultTunnelPortOffset);

    public static bool IsLoopbackHost(string rawHost)
    {
        var host = AddressClassifier.NormalizeHost(rawHost).ToLowerInvariant();
        return host is "127.0.0.1" or "::1" or "localhost";
    }

    /// <summary>Tunnel traffic crosses the public internet via Cloudflare: reject 6-digit PINs.</summary>
    public static bool IsValidTunnelSecret(string secret) => !PairingCrypto.IsValidPin(secret) && PairingCrypto.IsValidSecret(secret);

    public static string GenerateTunnelPassphrase(int length = 16)
    {
        if (length is < 12 or > 64) throw new ArgumentOutOfRangeException(nameof(length));
        return string.Create(length, 0, (span, _) =>
        {
            for (var i = 0; i < span.Length; i++) span[i] = PassphraseAlphabet[RandomNumberGenerator.GetInt32(PassphraseAlphabet.Length)];
        });
    }

    /// <summary>Accepts wss://… for any host and ws://… strictly for loopback development and tests.</summary>
    public static TunnelEndpoint? ParseTunnelUrl(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0 || !Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)) return null;
        var scheme = uri.Scheme.ToLowerInvariant();
        if (scheme is not ("wss" or "ws")) return null;
        if (uri.UserInfo.Length > 0) return null;
        var host = AddressClassifier.NormalizeHost(uri.Host);
        if (host.Length == 0) return null;
        var secure = scheme == "wss";
        if (!secure && !IsLoopbackHost(host)) return null;
        var port = uri.IsDefaultPort || uri.Port <= 0 ? (secure ? 443 : 80) : uri.Port;
        if (port is < 1 or > 65_535) return null;
        var path = uri.AbsolutePath;
        if (path.Length == 0) path = "/";
        if (uri.Query.Length > 1) path += uri.Query;
        return new TunnelEndpoint(host, (ushort)port, path, secure);
    }

    [GeneratedRegex(@"https://([a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?\.trycloudflare\.com)(?![a-zA-Z0-9-]|\.[a-zA-Z0-9])")]
    private static partial Regex QuickTunnelRegex();

    /// <summary>Extracts a Quick Tunnel hostname from cloudflared output and returns wss://host.</summary>
    public static string? ParseQuickTunnelUrl(string logText)
    {
        foreach (Match match in QuickTunnelRegex().Matches(logText))
        {
            var host = match.Groups[1].Value.ToLowerInvariant();
            if (host == "api.trycloudflare.com") continue;
            return $"wss://{host}";
        }
        return null;
    }
}
