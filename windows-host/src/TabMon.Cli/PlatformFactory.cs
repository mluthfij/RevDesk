using TabMon.Host;

namespace TabMon.Cli;

internal static class PlatformFactory
{
    /// <summary>The native Windows layer on Windows builds; the dev platform elsewhere or with --dev.</summary>
    public static IHostPlatform Create(bool forceDev)
    {
#if WINDOWS
        if (!forceDev) return new TabMon.Windows.WindowsHostPlatform();
#endif
        _ = forceDev;
        return new DevHostPlatform();
    }
}
