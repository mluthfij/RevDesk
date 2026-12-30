using System.Globalization;

namespace TabMon.Core;

/// <summary>
/// Pairing payload encoded into the QR codes the host shows and the tablet scans. One QR carries every
/// route the host is reachable on, with the one shared secret:
/// <c>revdesk://connect?mode=…&amp;host=…&amp;port=…&amp;secret=…&amp;r=usb,127.0.0.1,47910&amp;r=lan,192.168.1.42,47910</c>
/// The tablet tries the r routes in order; mode/host/port repeat the first route for older tablets.
/// </summary>
public sealed class QrPayload
{
    public enum Mode
    {
        Lan,
        Remote,
        Wss,
        Usb,
    }

    public sealed record Route(Mode Mode, string Host, ushort Port);

    public Mode RouteMode { get; }
    public string Host { get; }
    public ushort Port { get; }
    public string Secret { get; }
    /// <summary>Every route, first one = mode/host/port. Routes whose secret rules fail are dropped.</summary>
    public IReadOnlyList<Route> Routes { get; }

    public QrPayload(Mode mode, string host, ushort port, string secret)
    {
        RouteMode = mode;
        Host = AddressClassifier.NormalizeHost(host);
        Port = port;
        Secret = secret;
        Routes = [new Route(mode, AddressClassifier.NormalizeHost(host), port)];
    }

    private QrPayload(IReadOnlyList<Route> routes, string secret)
    {
        RouteMode = routes[0].Mode;
        Host = routes[0].Host;
        Port = routes[0].Port;
        Secret = secret;
        Routes = routes;
    }

    /// <summary>All-in-one payload. Null when no route is valid for the secret.</summary>
    public static QrPayload? FromRoutes(IEnumerable<Route> routes, string secret)
    {
        var valid = new List<Route>();
        foreach (var route in routes)
        {
            var n = new QrPayload(route.Mode, route.Host, route.Port, secret).Normalized();
            if (n is null || valid.Any(v => v.Mode == n.RouteMode && v.Host == n.Host && v.Port == n.Port)) continue;
            valid.Add(new Route(n.RouteMode, n.Host, n.Port));
        }
        return valid.Count == 0 ? null : new QrPayload(valid, secret);
    }

    public static string ModeName(Mode mode) => mode switch
    {
        Mode.Lan => "lan",
        Mode.Remote => "remote",
        Mode.Wss => "wss",
        Mode.Usb => "usb",
        _ => throw new ArgumentOutOfRangeException(nameof(mode)),
    };

    private static Mode? ParseMode(string raw) => raw.ToLowerInvariant() switch
    {
        "lan" => Mode.Lan,
        "remote" => Mode.Remote,
        "wss" => Mode.Wss,
        "usb" => Mode.Usb,
        _ => null,
    };

    public string? EncodeUri()
    {
        var normalized = Normalized();
        if (normalized is null) return null;
        var parts = new List<string>
        {
            $"mode={ModeName(normalized.RouteMode)}",
            $"host={Uri.EscapeDataString(normalized.Host)}",
            $"port={normalized.Port}",
            $"secret={Uri.EscapeDataString(normalized.Secret)}",
        };
        if (Routes.Count > 1)
        {
            parts.AddRange(Routes.Select(r => $"r={ModeName(r.Mode)},{Uri.EscapeDataString(r.Host)},{r.Port}"));
        }
        return "revdesk://connect?" + string.Join('&', parts);
    }

    public static QrPayload? DecodeUri(string raw)
    {
        var trimmed = raw.Trim();
        if (!trimmed.StartsWith("revdesk://connect?", StringComparison.OrdinalIgnoreCase)) return null;
        var query = trimmed[(trimmed.IndexOf('?', StringComparison.Ordinal) + 1)..];
        var parameters = new Dictionary<string, string>();
        var rawRoutes = new List<string>();
        foreach (var pair in query.Split('&'))
        {
            var eq = pair.IndexOf('=', StringComparison.Ordinal);
            if (eq < 0) return null;
            var key = pair[..eq].ToLowerInvariant();
            var rawValue = pair[(eq + 1)..];
            if (key == "r")
            {
                rawRoutes.Add(rawValue);
                continue;
            }
            parameters[key] = Uri.UnescapeDataString(rawValue);
        }
        if (rawRoutes.Count > 0 && parameters.TryGetValue("secret", out var routeSecret) && routeSecret.Length > 0)
        {
            var routes = new List<Route>();
            foreach (var r in rawRoutes)
            {
                var f = r.Split(',');
                if (f.Length != 3 || ParseMode(f[0]) is not { } mode) continue;
                var host = Uri.UnescapeDataString(f[1]);
                if (host.Length == 0 || !ushort.TryParse(f[2], NumberStyles.None, CultureInfo.InvariantCulture, out var port) || port < 1) continue;
                routes.Add(new Route(mode, host, port));
            }
            if (FromRoutes(routes, routeSecret) is { } multi) return multi;
        }
        if (!parameters.TryGetValue("mode", out var modeRaw) || ParseMode(modeRaw) is not { } m) return null;
        if (!parameters.TryGetValue("host", out var h) || h.Length == 0) return null;
        if (!parameters.TryGetValue("secret", out var secret) || secret.Length == 0) return null;
        var defaultPort = m == Mode.Wss ? (ushort)443 : ProtocolConstants.DefaultPort;
        ushort p;
        if (parameters.TryGetValue("port", out var portRaw) && portRaw.Length > 0)
        {
            if (!ushort.TryParse(portRaw, NumberStyles.None, CultureInfo.InvariantCulture, out p) || p < 1) return null;
        }
        else
        {
            p = defaultPort;
        }
        return new QrPayload(m, h, p, secret).Normalized();
    }

    private QrPayload? Normalized()
    {
        if (Port < 1 || Host.Length == 0) return null;
        switch (RouteMode)
        {
            case Mode.Wss:
                if (!TunnelConfig.IsValidTunnelSecret(Secret) || TunnelConfig.ParseTunnelUrl(Host) is not { } endpoint) return null;
                return new QrPayload(Mode.Wss, endpoint.UrlString, endpoint.Port, Secret);
            case Mode.Usb:
            {
                if (!PairingCrypto.IsValidSecret(Secret) || Host.Contains('\r') || Host.Contains('\n')) return null;
                var clean = AddressClassifier.NormalizeHost(Host);
                return AddressClassifier.IsLoopbackHost(clean) ? new QrPayload(Mode.Usb, clean, Port, Secret) : null;
            }
            default:
            {
                if (!PairingCrypto.IsValidSecret(Secret) || Host.Contains('\r') || Host.Contains('\n')) return null;
                var clean = AddressClassifier.NormalizeHost(Host);
                return clean.Length == 0 ? null : new QrPayload(RouteMode, clean, Port, Secret);
            }
        }
    }
}
