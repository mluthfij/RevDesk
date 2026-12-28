using TabMon.Host;

namespace TabMon.Cli;

internal static class PlatformFactory
{
    /// <summary>The native layer on Windows 10 20H1 or later; the dev platform elsewhere or with --dev.</summary>
    public static IHostPlatform Create(bool forceDev)
    {
        if (!forceDev && OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041)) return new TabMon.Windows.WindowsHostPlatform();
        return new DevHostPlatform();
    }
}
