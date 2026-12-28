using System.Runtime.InteropServices;

[assembly: System.Runtime.Versioning.SupportedOSPlatform("windows10.0.19041")]

namespace TabMon.Windows;

/// <summary>The Win32 calls Vortice does not cover.</summary>
internal static partial class Native
{
    public const nint DpiAwarenessContextPerMonitorAwareV2 = -4;
    public const int ProcessPowerThrottling = 4;
    public const uint PowerThrottlingCurrentVersion = 1;
    public const uint PowerThrottlingExecutionSpeed = 0x1;
    public const uint PowerThrottlingIgnoreTimerResolution = 0x4;
    public const int PowerRequestDisplayRequired = 0;
    public const int PowerRequestSystemRequired = 1;
    public const uint PowerRequestContextSimpleString = 0x1;
    public const uint GenericAll = 0x10000000;
    public const uint DnsQueryRequestVersion1 = 1;
    public const uint DnsRequestPending = 9506;
    public const int QosTrafficTypeAudioVideo = 3;
    public const uint QosNonAdaptiveFlow = 0x2;

    [StructLayout(LayoutKind.Sequential)]
    public struct ProcessPowerThrottlingState
    {
        public uint Version;
        public uint ControlMask;
        public uint StateMask;
    }

    /// <summary>REASON_CONTEXT with POWER_REQUEST_CONTEXT_SIMPLE_STRING (the other union arm is never read).</summary>
    [StructLayout(LayoutKind.Sequential)]
    public struct ReasonContext
    {
        public uint Version;
        public uint Flags;
        public nint SimpleReasonString;
        private readonly nint _detailedRest1;
        private readonly nint _detailedRest2;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DnsServiceRegisterRequest
    {
        public uint Version;
        public uint InterfaceIndex;
        public nint ServiceInstance;
        public nint RegisterCompletionCallback;
        public nint QueryContext;
        public nint Credentials;
        public int UnicastEnabled;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct QosVersion
    {
        public ushort MajorVersion;
        public ushort MinorVersion;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct Point
    {
        public int X;
        public int Y;
    }

    // user32

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool SetProcessDpiAwarenessContext(nint value);

    [LibraryImport("user32.dll", SetLastError = true)]
    public static partial nint OpenInputDesktop(uint flags, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint desiredAccess);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool SetThreadDesktop(nint desktop);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool CloseDesktop(nint desktop);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool SetCursorPos(int x, int y);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool GetCursorPos(out Point point);

    // winmm

    [LibraryImport("winmm.dll")]
    public static partial uint timeBeginPeriod(uint period);

    [LibraryImport("winmm.dll")]
    public static partial uint timeEndPeriod(uint period);

    // kernel32

    [LibraryImport("kernel32.dll")]
    public static partial nint GetCurrentProcess();

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool SetProcessInformation(nint process, int informationClass, ref ProcessPowerThrottlingState information, uint size);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    public static partial nint PowerCreateRequest(ref ReasonContext context);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool PowerSetRequest(nint request, int requestType);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool PowerClearRequest(nint request, int requestType);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool CloseHandle(nint handle);

    // avrt (MMCSS)

    [LibraryImport("avrt.dll", SetLastError = true, StringMarshalling = StringMarshalling.Utf16)]
    public static partial nint AvSetMmThreadCharacteristicsW(string taskName, ref uint taskIndex);

    [LibraryImport("avrt.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool AvRevertMmThreadCharacteristics(nint handle);

    // dnsapi (DNS-SD, Windows 10 1903+)

    [LibraryImport("dnsapi.dll", StringMarshalling = StringMarshalling.Utf16)]
    public static partial nint DnsServiceConstructInstance(
        string serviceName, string hostName, nint ip4, nint ip6, ushort port, ushort priority, ushort weight,
        uint propertiesCount, nint keys, nint values);

    [LibraryImport("dnsapi.dll")]
    public static partial void DnsServiceFreeInstance(nint instance);

    [LibraryImport("dnsapi.dll")]
    public static partial uint DnsServiceRegister(ref DnsServiceRegisterRequest request, nint cancel);

    [LibraryImport("dnsapi.dll")]
    public static partial uint DnsServiceDeRegister(ref DnsServiceRegisterRequest request, nint cancel);

    // qwave

    [LibraryImport("qwave.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool QOSCreateHandle(ref QosVersion version, out nint handle);

    [LibraryImport("qwave.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool QOSCloseHandle(nint handle);

    [LibraryImport("qwave.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool QOSAddSocketToFlow(nint handle, nint socket, nint destination, int trafficType, uint flags, ref uint flowId);

    [LibraryImport("qwave.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool QOSRemoveSocketFromFlow(nint handle, nint socket, uint flowId, uint flags);
}
