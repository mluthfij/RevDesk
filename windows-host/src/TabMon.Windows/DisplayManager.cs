using System.Runtime.InteropServices;
using TabMon.Host;

namespace TabMon.Windows;

/// <summary>Multi-monitor / extended virtual display helpers for Windows 10/11.</summary>
public static class DisplayManager
{
    private static readonly string[] VirtualDisplayMarkers =
    [
        "virtual display",
        "iddsample",
        "mttvdd",
        "parsec virtual",
        "indirect display",
        "spacedesk",
        "amyuni",
        "usb mobile monitor",
    ];

    public static bool IsVirtualDisplayName(string text) =>
        VirtualDisplayMarkers.Any(marker => text.Contains(marker, StringComparison.OrdinalIgnoreCase));

    /// <summary>Switches Windows display topology from Duplicate/Single to Extend when a second monitor is attached.</summary>
    public static (bool Ok, string Message) EnsureExtendTopology()
    {
        var status = Native.SetDisplayConfig(0, 0, 0, 0, Native.SdcTopologyExtend | Native.SdcApply);
        if (status == 0) return (true, "Display topology set to Extend.");
        return (false, $"Windows could not switch to Extend mode (error {status}). Check that a second or virtual monitor is attached.");
    }

    /// <summary>Checks whether any virtual display adapter (IddCx) is installed, even if currently detached.</summary>
    public static unsafe bool HasVirtualDisplayAdapter()
    {
        var device = new Native.DisplayDeviceW { Size = (uint)Marshal.SizeOf<Native.DisplayDeviceW>() };
        for (uint i = 0; Native.EnumDisplayDevicesW(null, i, &device, 0); i++)
        {
            var str = ReadFixed(device.DeviceString, 128);
            var id = ReadFixed(device.DeviceId, 128);
            if (IsVirtualDisplayName(str) || IsVirtualDisplayName(id)) return true;
        }
        return false;
    }

    private static unsafe string ReadFixed(char* ptr, int length)
    {
        var end = 0;
        while (end < length && ptr[end] != '\0') end++;
        return new string(ptr, 0, end);
    }
}
