using System.Globalization;
using System.Text;

namespace TabMon.Core;

public enum PointerAction : byte
{
    /// <summary>Moves the pointer; with a button held this is a drag.</summary>
    Move = 0,
    Down = 1,
    Up = 2,
    /// <summary>Press / release at the host's current cursor position (trackpad mode; x/y ignored).</summary>
    DownHere = 3,
    UpHere = 4,
    /// <summary>Starts a trackpad tap-and-drag at the current cursor with click count 1.</summary>
    DownDragHere = 5,
}

public enum PointerButton : byte
{
    Left = 0,
    Right = 1,
}

/// <summary>
/// Positions are fractions of the video frame: 0 = left/top edge, 65535 = right/bottom edge, so the
/// host maps them onto the display whatever its size or DPI.
/// </summary>
public readonly record struct InputPointerPayload(PointerAction Action, PointerButton Button, ushort X, ushort Y)
{
    public const int Size = 6;

    public byte[] Encode() => new ByteWriter(Size).U8((byte)Action).U8((byte)Button).U16(X).U16(Y).ToArray();

    public static InputPointerPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var rawAction = r.U8();
        var rawButton = r.U8();
        if (rawAction > 5) throw ProtocolException.Invalid($"pointer action={rawAction}");
        if (rawButton > 1) throw ProtocolException.Invalid($"pointer button={rawButton}");
        return new InputPointerPayload((PointerAction)rawAction, (PointerButton)rawButton, r.U16(), r.U16());
    }
}

/// <summary>A two-finger scroll gesture and the momentum the tablet adds after a flick.</summary>
public enum ScrollPhase : byte
{
    Began = 1,
    Changed = 2,
    Ended = 3,
    MomentumBegan = 4,
    Momentum = 5,
    MomentumEnded = 6,
    /// <summary>Same as Began, but scrolls at the host's current cursor position (trackpad mode).</summary>
    BeganAtCursor = 7,
}

/// <summary>
/// dx/dy: how far the fingers moved, in 1/65535 of the video width/height (positive = right / down;
/// content follows the fingers). x/y: where the fingers are, as in INPUT_POINTER.
/// </summary>
public readonly record struct InputScrollPayload(ScrollPhase Phase, short Dx, short Dy, ushort X, ushort Y)
{
    public const int Size = 9;

    public byte[] Encode() => new ByteWriter(Size).U8((byte)Phase).I16(Dx).I16(Dy).U16(X).U16(Y).ToArray();

    public static InputScrollPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var rawPhase = r.U8();
        if (rawPhase is < 1 or > 7) throw ProtocolException.Invalid($"scroll phase={rawPhase}");
        return new InputScrollPayload((ScrollPhase)rawPhase, r.I16(), r.I16(), r.U16(), r.U16());
    }
}

/// <summary>Direction the fingers moved across the tablet.</summary>
public enum SwipeDirection : byte
{
    Up = 1,
    Down = 2,
    Left = 3,
    Right = 4,
}

/// <summary>Multi-finger swipe gesture; x/y locate the gesture on the video frame (0..65535).</summary>
public readonly record struct InputSwipePayload(byte Fingers, SwipeDirection Direction, ushort X, ushort Y)
{
    public const int Size = 6;

    public byte[] Encode() => new ByteWriter(Size).U8(Fingers).U8((byte)Direction).U16(X).U16(Y).ToArray();

    public static InputSwipePayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var fingers = r.U8();
        var rawDirection = r.U8();
        if (fingers == 0) throw ProtocolException.Invalid($"swipe fingers={fingers}");
        if (rawDirection is < 1 or > 4) throw ProtocolException.Invalid($"swipe direction={rawDirection}");
        return new InputSwipePayload(fingers, (SwipeDirection)rawDirection, r.U16(), r.U16());
    }
}

public enum SwipeTrackPhase : byte
{
    Began = 1,
    Changed = 2,
    /// <summary>The fingers lifted: the host decides from travel and speed whether the swipe completes.</summary>
    Ended = 3,
    /// <summary>The touch was taken away: always snap back.</summary>
    Cancelled = 4,
}

public enum SwipeAxis : byte
{
    /// <summary>Desktops left / right.</summary>
    Horizontal = 1,
    /// <summary>Task view (up) / app windows (down).</summary>
    Vertical = 2,
}

/// <summary>
/// [phase:1][axis:1][travel:i32][velocity:i32][x:2][y:2]. travel: movement along the axis since the
/// fingers first touched, in 1/65535 of the video width (horizontal) or height (vertical), positive
/// right / down. velocity: speed along the axis at release, in the same units per second.
/// </summary>
public readonly record struct InputSwipeTrackPayload(SwipeTrackPhase Phase, SwipeAxis Axis, int Travel, int Velocity, ushort X, ushort Y)
{
    public const int Size = 14;

    public byte[] Encode() => new ByteWriter(Size).U8((byte)Phase).U8((byte)Axis).I32(Travel).I32(Velocity).U16(X).U16(Y).ToArray();

    public static InputSwipeTrackPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var rawPhase = r.U8();
        var rawAxis = r.U8();
        if (rawPhase is < 1 or > 4) throw ProtocolException.Invalid($"swipe phase={rawPhase}");
        if (rawAxis is < 1 or > 2) throw ProtocolException.Invalid($"swipe axis={rawAxis}");
        return new InputSwipeTrackPayload((SwipeTrackPhase)rawPhase, (SwipeAxis)rawAxis, r.I32(), r.I32(), r.U16(), r.U16());
    }
}

/// <summary>Relative finger travel for trackpad mode, in 1/65535 of the video width/height (signed).</summary>
public readonly record struct InputMoveRelPayload(short Dx, short Dy)
{
    public const int Size = 4;

    public byte[] Encode() => new ByteWriter(Size).I16(Dx).I16(Dy).ToArray();

    public static InputMoveRelPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        return new InputMoveRelPayload(r.I16(), r.I16());
    }
}

/// <summary>Staged UTF-8 text sent from the tablet's virtual keyboard bar.</summary>
public sealed record InputTextPayload(string Text, bool SubmitEnter = false)
{
    public const int MaxBytes = 4_096;
    public const byte FlagSubmitEnter = 1;
    private static readonly UTF8Encoding StrictUtf8 = new(false, throwOnInvalidBytes: true);

    public byte[] Encode()
    {
        var utf8 = Encoding.UTF8.GetBytes(Text);
        var length = Math.Min(utf8.Length, MaxBytes);
        return new ByteWriter(3 + length)
            .U8(SubmitEnter ? FlagSubmitEnter : (byte)0).U16((ushort)length).Bytes(utf8.AsSpan(0, length)).ToArray();
    }

    public static InputTextPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var flags = r.U8();
        var length = r.U16();
        if (length > MaxBytes) throw new ProtocolException(ProtocolErrorKind.PayloadTooLarge, length.ToString(CultureInfo.InvariantCulture));
        var raw = r.Bytes(length);
        string text;
        try
        {
            text = StrictUtf8.GetString(raw);
        }
        catch (DecoderFallbackException)
        {
            throw ProtocolException.Invalid("invalid utf8 text");
        }
        return new InputTextPayload(text, (flags & FlagSubmitEnter) != 0);
    }
}

public enum SpecialKey : byte
{
    Return = 1,
    Backspace = 2,
    Tab = 3,
    Escape = 4,
}

public readonly record struct InputKeyPayload(SpecialKey Key)
{
    public const int Size = 1;

    public byte[] Encode() => [(byte)Key];

    public static InputKeyPayload Decode(ReadOnlySpan<byte> data)
    {
        var raw = new ByteReader(data).U8();
        if (raw is < 1 or > 4) throw ProtocolException.Invalid($"special key={raw}");
        return new InputKeyPayload((SpecialKey)raw);
    }
}

/// <summary>Modifier keys held with a physical key.</summary>
[Flags]
public enum HardwareKeyModifiers : byte
{
    None = 0,
    Shift = 1 << 0,
    Control = 1 << 1,
    Option = 1 << 2,
    Command = 1 << 3,
    CapsLock = 1 << 4,
    Function = 1 << 5,
}

/// <summary>
/// One key of a physical keyboard attached to the tablet, already translated to a macOS virtual key
/// code (kVK_*): [flags:1][keyCode:u16][modifiers:1]. flags bit 0 = pressed, bit 1 = auto-repeat.
/// </summary>
public readonly record struct InputHardwareKeyPayload(bool Down, bool IsRepeat, ushort KeyCode, HardwareKeyModifiers Modifiers)
{
    public const int Size = 4;
    public const byte FlagDown = 1 << 0;
    public const byte FlagRepeat = 1 << 1;
    /// <summary>kVK_UpArrow is 126; nothing on a Mac keyboard goes past 127.</summary>
    public const ushort MaxKeyCode = 127;

    public byte[] Encode() => new ByteWriter(Size)
        .U8((byte)((Down ? FlagDown : 0) | (IsRepeat ? FlagRepeat : 0))).U16(KeyCode).U8((byte)Modifiers).ToArray();

    public static InputHardwareKeyPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var flags = r.U8();
        var keyCode = r.U16();
        var modifiers = (HardwareKeyModifiers)r.U8();
        if (keyCode > MaxKeyCode) throw ProtocolException.Invalid($"hardware key={keyCode}");
        return new InputHardwareKeyPayload((flags & FlagDown) != 0, (flags & FlagRepeat) != 0, keyCode, modifiers);
    }

    /// <summary>Command 55 / 54, Shift 56 / 60, Caps Lock 57, Option 58 / 61, Control 59 / 62, Function 63.</summary>
    public static readonly IReadOnlySet<ushort> ModifierKeyCodes = new HashSet<ushort> { 54, 55, 56, 57, 58, 59, 60, 61, 62, 63 };

    public bool IsModifierKey => ModifierKeyCodes.Contains(KeyCode);

    /// <summary>Keys whose name is safe to log: they type no character.</summary>
    public bool IsCharacterKey => KeyCode switch
    {
        36 or 48 or 51 or 53 or 76 or 71 => false,
        >= 96 and <= 127 => false,
        _ => !IsModifierKey,
    };
}

/// <summary>Buttons held on a physical mouse.</summary>
[Flags]
public enum MouseButtons : byte
{
    None = 0,
    Left = 1 << 0,
    Right = 1 << 1,
    Middle = 1 << 2,
    Back = 1 << 3,
    Forward = 1 << 4,
}

/// <summary>
/// One report of a physical mouse read raw from the tablet's kernel:
/// [dx:i16][dy:i16][buttons:u8][wheelV:i8][wheelH:i8].
/// </summary>
public readonly record struct InputMouseRelPayload(short Dx, short Dy, MouseButtons Buttons, sbyte WheelV, sbyte WheelH)
{
    public const int Size = 7;

    /// <summary>In the order they are pressed and released when several change in one report.</summary>
    public static readonly MouseButtons[] AllButtons = [MouseButtons.Left, MouseButtons.Right, MouseButtons.Middle, MouseButtons.Back, MouseButtons.Forward];

    public byte[] Encode() => new ByteWriter(Size)
        .I16(Dx).I16(Dy).U8((byte)Buttons).U8(unchecked((byte)WheelV)).U8(unchecked((byte)WheelH)).ToArray();

    public static InputMouseRelPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        return new InputMouseRelPayload(r.I16(), r.I16(), (MouseButtons)r.U8(), unchecked((sbyte)r.U8()), unchecked((sbyte)r.U8()));
    }
}

/// <summary>Pointer acceleration for a raw mouse: slow movements stay precise, fast ones cross the screen.</summary>
public static class MouseAcceleration
{
    public const double DefaultScaling = 0.6875;
    public const double SpeedCap = 40.0;
    public const double BaseGain = 0.6;

    public static (double Dx, double Dy) Points(short dx, short dy, double scaling = DefaultScaling)
    {
        var speed = Math.Sqrt((double)dx * dx + (double)dy * dy);
        if (speed <= 0) return (0, 0);
        var s = Math.Max(0, Math.Min(scaling, 3));
        var gain = BaseGain * (1 + s * Math.Min(speed, SpeedCap) / 16);
        return (dx * gain, dy * gain);
    }
}

public abstract record TextSegment
{
    public sealed record Text(string Value) : TextSegment;

    public sealed record ReturnKey : TextSegment;
}

public readonly record struct PointD(double X, double Y);

public readonly record struct RectD(double X, double Y, double Width, double Height)
{
    public double MinX => X;
    public double MinY => Y;
    public double MaxX => X + Width;
    public double MaxY => Y + Height;
    public bool IsEmpty => Width <= 0 || Height <= 0;

    public bool Contains(PointD p) => p.X >= MinX && p.X < MaxX && p.Y >= MinY && p.Y < MaxY;
}

/// <summary>Pure geometry for touch input (unit-tested; the injection side lives in the host).</summary>
public static class InputMapping
{
    public const double FullScale = 65_535.0;
    public const double DefaultTrackpadScale = 1.25;

    /// <summary>A normalized position on a display's bounds, kept inside the display.</summary>
    public static PointD Point(ushort x, ushort y, RectD bounds) => new(
        Math.Min(bounds.MinX + x / FullScale * bounds.Width, bounds.MaxX - 1),
        Math.Min(bounds.MinY + y / FullScale * bounds.Height, bounds.MaxY - 1));

    /// <summary>Normalized finger movement in display units on a display of width × height.</summary>
    public static (double Dx, double Dy) Distance(short dx, short dy, double width, double height) =>
        (dx / FullScale * width, dy / FullScale * height);

    /// <summary>Applies relative trackpad movement, clamping to the nearest display.</summary>
    public static PointD RelativePoint(
        PointD current, short dx, short dy, double width, double height, IReadOnlyList<RectD> displayBounds,
        double scale = DefaultTrackpadScale)
    {
        var (ddx, ddy) = Distance(dx, dy, width, height);
        return Clamp(new PointD(current.X + ddx * scale, current.Y + ddy * scale), displayBounds);
    }

    /// <summary>The candidate if it lies on a display, else the nearest point of the nearest display.</summary>
    public static PointD Clamp(PointD candidate, IReadOnlyList<RectD> displayBounds)
    {
        if (displayBounds.Count == 0) return candidate;
        if (displayBounds.Any(r => r.Contains(candidate))) return candidate;
        var best = candidate;
        var bestDist = double.PositiveInfinity;
        foreach (var rect in displayBounds)
        {
            if (rect.IsEmpty) continue;
            var clamped = new PointD(
                Math.Min(Math.Max(candidate.X, rect.MinX), rect.MaxX - 1),
                Math.Min(Math.Max(candidate.Y, rect.MinY), rect.MaxY - 1));
            var dist = Math.Sqrt(Math.Pow(candidate.X - clamped.X, 2) + Math.Pow(candidate.Y - clamped.Y, 2));
            if (dist < bestDist)
            {
                bestDist = dist;
                best = clamped;
            }
        }
        return best;
    }

    /// <summary>
    /// Splits text into Return keys and chunks of at most maxUtf16Units UTF-16 code units, never
    /// breaking a grapheme (surrogate pairs, emoji sequences).
    /// </summary>
    public static List<TextSegment> SplitTextSegments(string input, int maxUtf16Units = 16)
    {
        var normalized = input.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        var lines = normalized.Split('\n');
        var result = new List<TextSegment>();
        for (var lineIndex = 0; lineIndex < lines.Length; lineIndex++)
        {
            if (lineIndex > 0) result.Add(new TextSegment.ReturnKey());
            var line = lines[lineIndex];
            if (line.Length == 0) continue;
            var current = new StringBuilder();
            var units = 0;
            var elements = StringInfo.GetTextElementEnumerator(line);
            while (elements.MoveNext())
            {
                var ch = elements.GetTextElement();
                if (units > 0 && units + ch.Length > maxUtf16Units)
                {
                    result.Add(new TextSegment.Text(current.ToString()));
                    current.Clear();
                    units = 0;
                }
                current.Append(ch);
                units += ch.Length;
            }
            if (current.Length > 0) result.Add(new TextSegment.Text(current.ToString()));
        }
        return result;
    }
}

/// <summary>
/// Synthesized events need the click count. A press is part of a double/triple click when it follows
/// the previous press of the same button within the double-click interval and lands close to it.
/// </summary>
public sealed class ClickCounter
{
    public const double MaxDistance = 24.0;

    private double _lastDownAt = double.NegativeInfinity;
    private PointD _lastPoint;
    private PointerButton? _lastButton;

    public int Count { get; private set; }

    public int Press(PointerButton button, PointD point, double now, double interval)
    {
        var close = Math.Sqrt(Math.Pow(point.X - _lastPoint.X, 2) + Math.Pow(point.Y - _lastPoint.Y, 2)) <= MaxDistance;
        Count = button == _lastButton && now - _lastDownAt <= interval && close ? Math.Min(Count + 1, 3) : 1;
        _lastDownAt = now;
        _lastPoint = point;
        _lastButton = button;
        return Count;
    }

    public void Reset()
    {
        Count = 0;
        _lastDownAt = double.NegativeInfinity;
        _lastPoint = default;
        _lastButton = null;
    }
}
