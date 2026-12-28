using System.Net.NetworkInformation;
using System.Net.Sockets;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>The addresses a tablet can use to reach this PC, and how a connected tablet came in.</summary>
public static class NetworkInfo
{
    public sealed record Interface(string Name, string Address);

    public sealed record ClassifiedAddress(string Name, string Address, AddressClassifier.Kind Kind, bool IsIPv6, bool HasGateway);

    // macOS: bridges, AirDrop/AWDL and friends. Windows: the NAT switches of WSL and Hyper-V's
    // Default Switch, which a tablet on the Wi-Fi can never reach.
    private static readonly string[] IgnoredNamePrefixes = ["bridge", "awdl", "llw", "anpi", "ap", "nan", "vEthernet (WSL", "vEthernet (Default Switch)"];

    // Windows names adapters after the user ("Wi-Fi", "Ethernet 2"): overlay VPNs show in the description.
    private static readonly string[] VpnDescriptionHints = ["zerotier", "wireguard", "tailscale", "tap-windows", "openvpn", "wintun", "hamachi", "nordlynx"];

    /// <summary>IPv4 addresses the tablet can reach on local Wi-Fi/Ethernet (skips VPN tunnels and bridges).</summary>
    public static IReadOnlyList<Interface> LanAddresses() =>
        [.. AllAddresses().Where(a => a.Kind == AddressClassifier.Kind.Lan && !a.IsIPv6).Select(a => new Interface(a.Name, a.Address))];

    /// <summary>VPN / overlay tunnel addresses (ZeroTier, WireGuard, Tailscale, CGNAT, IPv6 ULA).</summary>
    public static IReadOnlyList<ClassifiedAddress> VpnAddresses() => [.. AllAddresses().Where(a => a.Kind == AddressClassifier.Kind.Vpn)];

    /// <summary>All reachable non-loopback LAN and VPN addresses (IPv4 and non-link-local IPv6).</summary>
    public static IReadOnlyList<ClassifiedAddress> AllAddresses()
    {
        var result = new List<ClassifiedAddress>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        NetworkInterface[] interfaces;
        try
        {
            interfaces = NetworkInterface.GetAllNetworkInterfaces();
        }
        catch (NetworkInformationException)
        {
            return result;
        }
        foreach (var nic in interfaces)
        {
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            var name = nic.Name;
            if (IgnoredNamePrefixes.Any(p => name.StartsWith(p, StringComparison.Ordinal))) continue;
            var description = nic.Description.ToLowerInvariant();
            var vpnAdapter = nic.NetworkInterfaceType is NetworkInterfaceType.Tunnel or NetworkInterfaceType.Ppp
                || VpnDescriptionHints.Any(description.Contains);
            IPInterfaceProperties properties;
            try
            {
                properties = nic.GetIPProperties();
            }
            catch (NetworkInformationException)
            {
                continue;
            }
            var hasGateway = properties.GatewayAddresses.Any(g => !g.Address.Equals(System.Net.IPAddress.Any) && !g.Address.Equals(System.Net.IPAddress.IPv6Any));
            foreach (var unicast in properties.UnicastAddresses)
            {
                var ip = unicast.Address;
                if (ip.AddressFamily is not (AddressFamily.InterNetwork or AddressFamily.InterNetworkV6)) continue;
                if (System.Net.IPAddress.IsLoopback(ip)) continue;
                var isIPv6 = ip.AddressFamily == AddressFamily.InterNetworkV6;
                if (isIPv6 && ip.IsIPv6LinkLocal) continue;
                var raw = ip.ToString();
                var percent = raw.IndexOf('%', StringComparison.Ordinal);
                var stripped = percent >= 0 ? raw[..percent] : raw;
                var kind = vpnAdapter ? AddressClassifier.Kind.Vpn : AddressClassifier.Classify(name, stripped);
                if (kind is not (AddressClassifier.Kind.Lan or AddressClassifier.Kind.Vpn)) continue;
                if (!seen.Add($"{name}|{stripped}")) continue;
                result.Add(new ClassifiedAddress(name, stripped, kind, isIPv6, hasGateway));
            }
        }
        return [.. result
            .OrderBy(a => a.Kind == AddressClassifier.Kind.Lan ? 0 : 1)
            .ThenBy(a => a.IsIPv6 ? 1 : 0)
            .ThenBy(a => a.HasGateway ? 0 : 1)
            .ThenBy(a => a.Name.StartsWith("en", StringComparison.Ordinal) ? 0 : 1)
            .ThenBy(a => a.Name, StringComparer.Ordinal)
            .ThenBy(a => a.Address, StringComparer.Ordinal)];
    }

    /// <summary>How the tablet reached this host, for the device list: "USB", "LAN", "VPN", "WSS" or "Internet".</summary>
    public static string ConnectionKind(string ip, bool viaTunnel)
    {
        if (viaTunnel) return "WSS";
        switch (AddressClassifier.Classify(null, ip))
        {
            case AddressClassifier.Kind.Loopback:
                return "USB";
            case AddressClassifier.Kind.Vpn:
                return "VPN";
            case AddressClassifier.Kind.Lan:
                // ZeroTier/WireGuard often use 10.x: same /24 as a local VPN interface means VPN.
                var prefix = Prefix24(ip);
                return VpnAddresses().Any(a => Prefix24(a.Address) == prefix) ? "VPN" : "LAN";
            default:
                return "Internet";
        }
    }

    private static string Prefix24(string address) => string.Join('.', address.Split('.').Take(3));
}
