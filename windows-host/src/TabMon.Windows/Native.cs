using System.Runtime.CompilerServices;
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

    // SendInput constants
    public const uint InputMouse = 0;
    public const uint InputKeyboard = 1;
    public const uint MouseEventMove = 0x0001;
    public const uint MouseEventLeftDown = 0x0002;
    public const uint MouseEventLeftUp = 0x0004;
    public const uint MouseEventRightDown = 0x0008;
    public const uint MouseEventRightUp = 0x0010;
    public const uint MouseEventMiddleDown = 0x0020;
    public const uint MouseEventMiddleUp = 0x0040;
    public const uint MouseEventXDown = 0x0080;
    public const uint MouseEventXUp = 0x0100;
    public const uint MouseEventWheel = 0x0800;
    public const uint MouseEventHWheel = 0x1000;
    public const uint MouseEventVirtualDesk = 0x4000;
    public const uint MouseEventAbsolute = 0x8000;
    public const uint XButton1 = 0x0001;
    public const uint XButton2 = 0x0002;
    public const uint KeyEventExtendedKey = 0x0001;
    public const uint KeyEventKeyUp = 0x0002;
    public const uint KeyEventUnicode = 0x0004;
    public const uint MapVkToVsc = 0;
    public const int SmXVirtualScreen = 76;
    public const int SmYVirtualScreen = 77;
    public const int SmCxVirtualScreen = 78;
    public const int SmCyVirtualScreen = 79;
    public const uint GuiCaretBlinking = 0x00000001;
    public const uint SdcTopologyExtend = 0x00000004;
    public const uint SdcApply = 0x00000080;
    public const uint DisplayDeviceAttachedToDesktop = 0x00000001;
    public const int ErrorAccessDenied = 5;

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

    [StructLayout(LayoutKind.Sequential)]
    public struct Rect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MouseInput
    {
        public int Dx;
        public int Dy;
        public uint MouseData;
        public uint Flags;
        public uint Time;
        public nuint ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct KeybdInput
    {
        public ushort Vk;
        public ushort Scan;
        public uint Flags;
        public uint Time;
        public nuint ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct HardwareInput
    {
        public uint Msg;
        public ushort ParamL;
        public ushort ParamH;
    }

    [StructLayout(LayoutKind.Explicit)]
    public struct InputUnion
    {
        [FieldOffset(0)]
        public MouseInput Mouse;
        [FieldOffset(0)]
        public KeybdInput Keyboard;
        [FieldOffset(0)]
        public HardwareInput Hardware;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct Input
    {
        public uint Type;
        public InputUnion U;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct GuiThreadInfo
    {
        public uint Size;
        public uint Flags;
        public nint HwndActive;
        public nint HwndFocus;
        public nint HwndCapture;
        public nint HwndMenuOwner;
        public nint HwndMoveSize;
        public nint HwndCaret;
        public Rect RcCaret;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public unsafe struct DisplayDeviceW
    {
        public uint Size;
        public fixed char DeviceName[32];
        public fixed char DeviceString[128];
        public uint StateFlags;
        public fixed char DeviceId[128];
        public fixed char DeviceKey[128];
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

    [LibraryImport("user32.dll", SetLastError = true)]
    public static unsafe partial uint SendInput(uint count, Input* inputs, int size);

    [LibraryImport("user32.dll")]
    public static partial uint MapVirtualKeyW(uint code, uint mapType);

    [LibraryImport("user32.dll")]
    public static partial int GetSystemMetrics(int index);

    [LibraryImport("user32.dll")]
    public static partial uint GetDoubleClickTime();

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static unsafe partial bool EnumDisplayMonitors(
        nint hdc, nint clip, delegate* unmanaged[Stdcall]<nint, nint, Rect*, nint, int> proc, nint data);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static partial bool GetGUIThreadInfo(uint threadId, ref GuiThreadInfo info);

    [LibraryImport("user32.dll", SetLastError = true)]
    public static unsafe partial int GetClassNameW(nint hwnd, char* className, int maxCount);

    [LibraryImport("user32.dll")]
    public static partial int SetDisplayConfig(uint numPathArrayElements, nint pathArray, uint numModeInfoArrayElements, nint modeInfoArray, uint flags);

    [LibraryImport("user32.dll", EntryPoint = "EnumDisplayDevicesW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static unsafe partial bool EnumDisplayDevicesW(char* device, uint devNum, DisplayDeviceW* displayDevice, uint flags);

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
