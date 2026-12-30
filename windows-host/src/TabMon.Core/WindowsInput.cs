namespace TabMon.Core;

/// <summary>
/// Pure decision math for tracked three-finger swipes (shared semantics with Mac's SwipeTracking.swift).
/// </summary>
public static class SwipeTracking
{
    public const double Gain = 1.0;
    public const double CommitProgress = 0.3;
    public const double FlickSpeed = 0.5;
    public const double MinProgress = 0.02;

    /// <summary>
    /// Screens of progress: positive = fingers moving right (previous desktop) or up (Task View);
    /// negative = fingers moving left (next desktop) or down (Show Desktop).
    /// </summary>
    public static double Progress(SwipeAxis axis, int travel)
    {
        var fraction = travel / InputMapping.FullScale;
        return Gain * (axis == SwipeAxis.Horizontal ? fraction : -fraction);
    }

    public static double Speed(SwipeAxis axis, int velocity) => Progress(axis, velocity);

    public static bool ShouldComplete(double progress, double speed)
    {
        if (Math.Abs(progress) < MinProgress) return false;
        var towards = progress > 0 ? speed : -speed;
        if (towards <= -FlickSpeed) return false;
        if (towards >= FlickSpeed) return true;
        return Math.Abs(progress) >= CommitProgress;
    }

    public static SwipeDirection Direction(SwipeAxis axis, double progress) => axis switch
    {
        SwipeAxis.Horizontal => progress > 0 ? SwipeDirection.Right : SwipeDirection.Left,
        _ => progress > 0 ? SwipeDirection.Up : SwipeDirection.Down,
    };
}

/// <summary>A Win32 virtual key and whether it requires KEYEVENTF_EXTENDEDKEY.</summary>
public readonly record struct WindowsKey(ushort VirtualKey, bool Extended = false);

/// <summary>
/// Maps wire macOS virtual key codes (kVK_*), special keys, and Windows 3-finger gestures to Win32
/// virtual key codes. Pure C# so unit tests verify every mapping on any OS.
/// </summary>
public static class WindowsKeyMap
{
    // Win32 virtual key codes referenced by gestures and special keys.
    public const ushort VkBack = 0x08;
    public const ushort VkTab = 0x09;
    public const ushort VkReturn = 0x0D;
    public const ushort VkEscape = 0x1B;
    public const ushort VkSpace = 0x20;
    public const ushort VkLeft = 0x25;
    public const ushort VkUp = 0x26;
    public const ushort VkRight = 0x27;
    public const ushort VkDown = 0x28;
    public const ushort VkD = 0x44;
    public const ushort VkLWin = 0x5B;
    public const ushort VkRWin = 0x5C;
    public const ushort VkLShift = 0xA0;
    public const ushort VkRShift = 0xA1;
    public const ushort VkLControl = 0xA2;
    public const ushort VkRControl = 0xA3;
    public const ushort VkLMenu = 0xA4;
    public const ushort VkRMenu = 0xA5;

    private static readonly WindowsKey?[] Map = BuildMap();

    public static WindowsKey? FromMacKeyCode(ushort keyCode) =>
        keyCode < Map.Length ? Map[keyCode] : null;

    public static WindowsKey FromSpecialKey(SpecialKey key) => key switch
    {
        SpecialKey.Return => new(VkReturn),
        SpecialKey.Backspace => new(VkBack),
        SpecialKey.Tab => new(VkTab),
        SpecialKey.Escape => new(VkEscape),
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, null),
    };

    /// <summary>
    /// Windows 10/11 gesture shortcuts for three-finger swipes:
    /// Up = Task View (Win+Tab), Down = Show Desktop (Win+D),
    /// Left = Next virtual desktop (Ctrl+Win+Right), Right = Previous virtual desktop (Ctrl+Win+Left).
    /// </summary>
    public static (WindowsKey[] Keys, string Label) SwipeShortcut(SwipeDirection direction) => direction switch
    {
        SwipeDirection.Up => ([new(VkLWin, true), new(VkTab)], "Task View (Win+Tab)"),
        SwipeDirection.Down => ([new(VkLWin, true), new(VkD)], "Show Desktop (Win+D)"),
        SwipeDirection.Left => ([new(VkLControl), new(VkLWin, true), new(VkRight, true)], "Desktop berikutnya (Ctrl+Win+→)"),
        SwipeDirection.Right => ([new(VkLControl), new(VkLWin, true), new(VkLeft, true)], "Desktop sebelumnya (Ctrl+Win+←)"),
        _ => throw new ArgumentOutOfRangeException(nameof(direction), direction, null),
    };

    private static WindowsKey?[] BuildMap()
    {
        var table = new WindowsKey?[InputHardwareKeyPayload.MaxKeyCode + 1];

        // Letters (ANSI kVK_ANSI_*)
        table[0] = new(0x41);  // A
        table[1] = new(0x53);  // S
        table[2] = new(0x44);  // D
        table[3] = new(0x46);  // F
        table[4] = new(0x48);  // H
        table[5] = new(0x47);  // G
        table[6] = new(0x5A);  // Z
        table[7] = new(0x58);  // X
        table[8] = new(0x43);  // C
        table[9] = new(0x56);  // V
        table[11] = new(0x42); // B
        table[12] = new(0x51); // Q
        table[13] = new(0x57); // W
        table[14] = new(0x45); // E
        table[15] = new(0x52); // R
        table[16] = new(0x59); // Y
        table[17] = new(0x54); // T
        table[31] = new(0x4F); // O
        table[32] = new(0x55); // U
        table[34] = new(0x49); // I
        table[35] = new(0x50); // P
        table[37] = new(0x4C); // L
        table[38] = new(0x4A); // J
        table[40] = new(0x4B); // K
        table[45] = new(0x4E); // N
        table[46] = new(0x4D); // M

        // Digits
        table[18] = new(0x31); // 1
        table[19] = new(0x32); // 2
        table[20] = new(0x33); // 3
        table[21] = new(0x34); // 4
        table[22] = new(0x36); // 6
        table[23] = new(0x35); // 5
        table[25] = new(0x39); // 9
        table[26] = new(0x37); // 7
        table[28] = new(0x38); // 8
        table[29] = new(0x30); // 0

        // Punctuation (US layout)
        table[24] = new(0xBB); // Equals (VK_OEM_PLUS)
        table[27] = new(0xBD); // Minus (VK_OEM_MINUS)
        table[30] = new(0xDD); // RightBracket (VK_OEM_6)
        table[33] = new(0xDB); // LeftBracket (VK_OEM_4)
        table[39] = new(0xDE); // Quote (VK_OEM_7)
        table[41] = new(0xBA); // Semicolon (VK_OEM_1)
        table[42] = new(0xDC); // Backslash (VK_OEM_5)
        table[43] = new(0xBC); // Comma (VK_OEM_COMMA)
        table[44] = new(0xBF); // Slash (VK_OEM_2)
        table[47] = new(0xBE); // Period (VK_OEM_PERIOD)
        table[50] = new(0xC0); // Grave (VK_OEM_3)

        // Core editing & modifiers
        table[36] = new(VkReturn);
        table[48] = new(VkTab);
        table[49] = new(VkSpace);
        table[51] = new(VkBack);
        table[53] = new(VkEscape);
        table[54] = new(VkRWin, true);
        table[55] = new(VkLWin, true);
        table[56] = new(VkLShift);
        table[57] = new(0x14); // CapsLock (VK_CAPITAL)
        table[58] = new(VkLMenu);
        table[59] = new(VkLControl);
        table[60] = new(VkRShift);
        table[61] = new(VkRMenu, true);
        table[62] = new(VkRControl, true);

        // Keypad
        table[65] = new(0x6E); // VK_DECIMAL
        table[67] = new(0x6A); // VK_MULTIPLY
        table[69] = new(0x6B); // VK_ADD
        table[71] = new(0x90, true); // VK_NUMLOCK
        table[75] = new(0x6F, true); // VK_DIVIDE
        table[76] = new(VkReturn, true); // Keypad Enter
        table[78] = new(0x6D); // VK_SUBTRACT
        table[81] = new(0xBB); // Keypad Equals → '='
        table[82] = new(0x60); // 0
        table[83] = new(0x61); // 1
        table[84] = new(0x62); // 2
        table[85] = new(0x63); // 3
        table[86] = new(0x64); // 4
        table[87] = new(0x65); // 5
        table[88] = new(0x66); // 6
        table[89] = new(0x67); // 7
        table[91] = new(0x68); // 8
        table[92] = new(0x69); // 9

        // Function & navigation keys
        table[96] = new(0x74);  // F5
        table[97] = new(0x75);  // F6
        table[98] = new(0x76);  // F7
        table[99] = new(0x72);  // F3
        table[100] = new(0x77); // F8
        table[101] = new(0x78); // F9
        table[103] = new(0x7A); // F11
        table[105] = new(0x2C, true); // F13 → PrintScreen
        table[109] = new(0x79); // F10
        table[111] = new(0x7B); // F12
        table[114] = new(0x2D, true); // Help / Insert
        table[115] = new(0x24, true); // Home
        table[116] = new(0x21, true); // PageUp
        table[117] = new(0x2E, true); // ForwardDelete
        table[118] = new(0x73); // F4
        table[119] = new(0x23, true); // End
        table[120] = new(0x71); // F2
        table[121] = new(0x22, true); // PageDown
        table[122] = new(0x70); // F1
        table[123] = new(VkLeft, true);
        table[124] = new(VkRight, true);
        table[125] = new(VkDown, true);
        table[126] = new(VkUp, true);

        return table;
    }
}

/// <summary>
/// Converts normalized natural two-finger scroll deltas into Win32 WHEEL_DELTA units (120 per notch)
/// without losing sub-notch movement across small touch updates.
/// </summary>
public sealed class WheelAccumulator
{
    public const int WheelDelta = 120;
    public const double DefaultPixelsPerNotch = 96.0;

    private double _remainderV;
    private double _remainderH;

    public void Reset()
    {
        _remainderV = 0;
        _remainderH = 0;
    }

    /// <summary>
    /// Wire scroll convention: +dy drags content down (Win32 +WHEEL scrolls up to reveal content above);
    /// +dx drags content right (Win32 -HWHEEL scrolls left to reveal content on the left).
    /// </summary>
    public (int WheelV, int WheelH) Add(short dx, short dy, double targetWidth, double targetHeight, double pixelsPerNotch = DefaultPixelsPerNotch)
    {
        var (px, py) = InputMapping.Distance(dx, dy, targetWidth, targetHeight);
        var scale = WheelDelta / Math.Max(1.0, pixelsPerNotch);
        _remainderV += py * scale;
        _remainderH += -px * scale;
        var outV = (int)Math.Truncate(_remainderV);
        var outH = (int)Math.Truncate(_remainderH);
        _remainderV -= outV;
        _remainderH -= outH;
        return (outV, outH);
    }

    public static (int WheelV, int WheelH) Raw(sbyte wheelV, sbyte wheelH) => (wheelV * WheelDelta, wheelH * WheelDelta);
}

/// <summary>Converts physical virtual-desktop pixel coordinates to Win32 SendInput absolute units (0..65535).</summary>
public static class VirtualDesktopCoords
{
    public static (int AbsX, int AbsY) ToAbsolute(double x, double y, int virtualLeft, int virtualTop, int virtualWidth, int virtualHeight)
    {
        var w = Math.Max(1, virtualWidth);
        var h = Math.Max(1, virtualHeight);
        var cx = Math.Clamp(x, virtualLeft, virtualLeft + w - 1);
        var cy = Math.Clamp(y, virtualTop, virtualTop + h - 1);
        var absX = w == 1 ? 0 : (int)Math.Round((cx - virtualLeft) * 65_535.0 / (w - 1));
        var absY = h == 1 ? 0 : (int)Math.Round((cy - virtualTop) * 65_535.0 / (h - 1));
        return (Math.Clamp(absX, 0, 65_535), Math.Clamp(absY, 0, 65_535));
    }
}
