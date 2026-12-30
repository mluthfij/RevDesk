using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using TabMon.Core;
using TabMon.Host;

namespace TabMon.Windows;

/// <summary>
/// Injects tablet touch, trackpad, physical mouse, wheel, Windows three-finger gestures, virtual
/// keyboard text, special keys, and physical keyboard events through Win32 SendInput on one FIFO
/// worker thread so input never blocks network control or UI threads.
/// </summary>
internal sealed class WindowsInputInjector : IInputInjector, IDisposable
{
    private static readonly nuint EventMarker = unchecked((nuint)0x52455644_45534B01UL); // "REVDESK\1"
    private readonly int _videoWidth;
    private readonly int _videoHeight;
    private readonly BlockingCollection<Action> _work = new();
    private readonly Thread _worker;
    private readonly WheelAccumulator _wheel = new();
    private readonly HashSet<ushort> _heldMacKeys = [];

    [ThreadStatic]
    private static List<RectD>? _monitorRects;

    // Worker-thread state.
    private InjectorMode _mode = InjectorMode.Off;
    private DisplayTarget? _target;
    private PointerButton? _pressed;
    private PointD _lastPoint;
    private bool _hasLastPoint;
    private ulong _lastMoveRelMs;
    private bool _hasLastMoveRel;
    private int _movesWhilePressed;
    private bool _inScroll;
    private (SwipeAxis Axis, double Progress)? _trackedSwipe;
    private MouseButtons _rawButtons;
    private PointD _rawCursor;
    private ulong _rawCursorMs;
    private bool _hasRawCursor;
    private bool _warnedAccessDenied;
    private Timer? _focusTimer;
    private int _focusCheckSeq;
    private bool _disposed;

    public WindowsInputInjector(int videoWidth, int videoHeight)
    {
        _videoWidth = Math.Max(1, videoWidth);
        _videoHeight = Math.Max(1, videoHeight);
        _worker = new Thread(Run) { IsBackground = true, Name = "tabmon.input", Priority = ThreadPriority.Highest };
        _worker.SetApartmentState(ApartmentState.STA);
        _worker.Start();
    }

    public event Action? TextInputFocused;

    public void SetMode(InjectorMode mode) => Post(() =>
    {
        if (mode == _mode) return;
        FinishOpenGestures();
        ReleaseHeldKeys();
        ReleaseRawButtons();
        _mode = mode;
    });

    public void SetTarget(DisplayTarget? target) => Post(() => _target = target);

    public void Reset() => Post(() =>
    {
        FinishOpenGestures();
        ReleaseHeldKeys();
        ReleaseRawButtons();
    });

    public void Handle(InputPointerPayload pointer) => Post(() => Pointer(pointer));

    public void Handle(InputScrollPayload scroll) => Post(() => Scroll(scroll));

    public void Handle(InputSwipePayload swipe) => Post(() => Swipe(swipe));

    public void Handle(InputSwipeTrackPayload track) => Post(() => SwipeTrack(track));

    public void Handle(InputMoveRelPayload moveRel) => Post(() => MoveRelative(moveRel));

    public void Handle(InputTextPayload text) => Post(() => TypeText(text));

    public void Handle(InputKeyPayload key) => Post(() => PressSpecialKey(key.Key));

    public void Handle(InputHardwareKeyPayload key) => Post(() => HardwareKey(key));

    public void Handle(InputMouseRelPayload mouse) => Post(() => RawMouse(mouse));

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _focusTimer?.Dispose();
        _focusTimer = null;
        try
        {
            _work.Add(() =>
            {
                FinishOpenGestures();
                ReleaseHeldKeys();
                ReleaseRawButtons();
            });
            _work.CompleteAdding();
        }
        catch (InvalidOperationException)
        {
        }
        if (Thread.CurrentThread != _worker) _worker.Join(TimeSpan.FromSeconds(2));
        _work.Dispose();
    }

    private void Post(Action action)
    {
        if (_disposed) return;
        try
        {
            _work.Add(action);
        }
        catch (InvalidOperationException)
        {
        }
    }

    private void Run()
    {
        foreach (var action in _work.GetConsumingEnumerable())
        {
            try
            {
                action();
            }
            catch (Exception e)
            {
                Log.Debug($"Input injection error: {e.Message}");
            }
        }
    }

    private void Pointer(InputPointerPayload p)
    {
        if (_mode == InjectorMode.Off) return;
        var bounds = TargetBounds();
        var atCursor = p.Action is PointerAction.DownHere or PointerAction.UpHere or PointerAction.DownDragHere;
        PointD point;
        if (p.Action == PointerAction.UpHere && _pressed is not null && _hasLastPoint)
        {
            point = _lastPoint;
        }
        else if (atCursor)
        {
            point = CurrentCursor(bounds, preferLast: p.Action == PointerAction.DownDragHere);
        }
        else
        {
            point = MapAbsolute(p.X, p.Y, bounds);
        }

        _lastPoint = point;
        _hasLastPoint = true;

        switch (p.Action)
        {
            case PointerAction.Move:
                if (_pressed is not null) _movesWhilePressed++;
                SendMouseMove(point);
                break;

            case PointerAction.Down:
            case PointerAction.DownHere:
            case PointerAction.DownDragHere:
                FinishOpenGestures();
                if (!atCursor) SendMouseMove(point);
                _pressed = p.Button;
                _movesWhilePressed = 0;
                SendMouseButton(p.Button == PointerButton.Left ? Native.MouseEventLeftDown : Native.MouseEventRightDown, point);
                if (_mode == InjectorMode.DryRun) Log.Info($"Touch (uji): tekan {p.Button} di ({point.X:0}, {point.Y:0})");
                break;

            case PointerAction.Up:
            case PointerAction.UpHere:
                if (_pressed is not { } held) return;
                var wasClick = held == PointerButton.Left && _movesWhilePressed == 0;
                _pressed = null;
                SendMouseButton(held == PointerButton.Left ? Native.MouseEventLeftUp : Native.MouseEventRightUp, point);
                if (wasClick && _mode == InjectorMode.Post) ScheduleTextFocusCheck();
                break;
        }
    }

    private void MoveRelative(InputMoveRelPayload m)
    {
        if (_mode == InjectorMode.Off) return;
        var bounds = TargetBounds();
        var now = MonotonicClock.NowMs;
        var preferLast = _pressed is not null || (_hasLastMoveRel && unchecked(now - _lastMoveRelMs) < 150);
        var current = CurrentCursor(bounds, preferLast);
        var allowed = _mode == InjectorMode.DryRun ? [bounds] : OnlineDisplayBounds(bounds);
        var next = InputMapping.RelativePoint(current, m.Dx, m.Dy, bounds.Width, bounds.Height, allowed);
        _lastPoint = next;
        _hasLastPoint = true;
        _lastMoveRelMs = now;
        _hasLastMoveRel = true;
        if (_pressed is not null) _movesWhilePressed++;
        SendMouseMove(next);
    }

    private void RawMouse(InputMouseRelPayload m)
    {
        if (_mode == InjectorMode.Off) return;
        var bounds = TargetBounds();
        var now = MonotonicClock.NowMs;
        var current = (_hasRawCursor && unchecked(now - _rawCursorMs) < 100) || (_mode == InjectorMode.DryRun && _hasRawCursor)
            ? _rawCursor
            : CurrentCursor(bounds, preferLast: false);
        var point = current;
        if (m.Dx != 0 || m.Dy != 0)
        {
            var allowed = _mode == InjectorMode.DryRun ? [bounds] : OnlineDisplayBounds(bounds);
            point = InputMapping.Clamp(new PointD(current.X + m.Dx, current.Y + m.Dy), allowed);
            SendMouseMove(point);
        }
        _rawCursor = point;
        _rawCursorMs = now;
        _hasRawCursor = true;
        _lastPoint = point;
        _hasLastPoint = true;

        var pressedNow = m.Buttons & ~_rawButtons;
        var releasedNow = _rawButtons & ~m.Buttons;
        foreach (var button in InputMouseRelPayload.AllButtons)
        {
            if (releasedNow.HasFlag(button))
            {
                _rawButtons &= ~button;
                SendRawButton(button, down: false, point);
            }
        }
        foreach (var button in InputMouseRelPayload.AllButtons)
        {
            if (pressedNow.HasFlag(button))
            {
                _rawButtons |= button;
                SendRawButton(button, down: true, point);
            }
        }
        if (m.WheelV != 0 || m.WheelH != 0)
        {
            var (v, h) = WheelAccumulator.Raw(m.WheelV, m.WheelH);
            SendWheel(v, h);
        }
    }

    private void Scroll(InputScrollPayload s)
    {
        if (_mode == InjectorMode.Off) return;
        var bounds = TargetBounds();
        switch (s.Phase)
        {
            case ScrollPhase.Began:
                FinishOpenGestures();
                var point = MapAbsolute(s.X, s.Y, bounds);
                _lastPoint = point;
                _hasLastPoint = true;
                SendMouseMove(point);
                _wheel.Reset();
                _inScroll = true;
                break;

            case ScrollPhase.BeganAtCursor:
                FinishOpenGestures();
                var recent = _hasLastMoveRel && unchecked(MonotonicClock.NowMs - _lastMoveRelMs) < 150;
                _lastPoint = CurrentCursor(bounds, preferLast: recent);
                _hasLastPoint = true;
                _wheel.Reset();
                _inScroll = true;
                break;

            case ScrollPhase.Changed:
            case ScrollPhase.Ended:
                if (!_inScroll) return;
                break;

            case ScrollPhase.MomentumBegan:
                _inScroll = false;
                break;

            case ScrollPhase.Momentum:
            case ScrollPhase.MomentumEnded:
                break;
        }

        var (wheelV, wheelH) = _wheel.Add(s.Dx, s.Dy, bounds.Width, bounds.Height);
        if (wheelV != 0 || wheelH != 0) SendWheel(wheelV, wheelH);
        if (s.Phase is ScrollPhase.Ended or ScrollPhase.MomentumEnded)
        {
            _inScroll = false;
            _wheel.Reset();
        }
    }

    private void Swipe(InputSwipePayload s)
    {
        if (_mode == InjectorMode.Off || s.Fingers != 3) return;
        FinishOpenGestures();
        FireWindowsSwipe(s.Direction);
    }

    private void SwipeTrack(InputSwipeTrackPayload t)
    {
        if (_mode == InjectorMode.Off) return;
        var progress = SwipeTracking.Progress(t.Axis, t.Travel);
        switch (t.Phase)
        {
            case SwipeTrackPhase.Began:
                FinishOpenGestures();
                _trackedSwipe = (t.Axis, progress);
                break;

            case SwipeTrackPhase.Changed:
                if (_trackedSwipe is { } open && open.Axis == t.Axis) _trackedSwipe = (t.Axis, progress);
                break;

            case SwipeTrackPhase.Ended:
                if (_trackedSwipe is not { } ended) return;
                _trackedSwipe = null;
                var speed = SwipeTracking.Speed(ended.Axis, t.Velocity);
                if (SwipeTracking.ShouldComplete(progress, speed))
                {
                    FireWindowsSwipe(SwipeTracking.Direction(ended.Axis, progress));
                }
                break;

            case SwipeTrackPhase.Cancelled:
                _trackedSwipe = null;
                break;
        }
    }

    private void FireWindowsSwipe(SwipeDirection direction)
    {
        var (keys, label) = WindowsKeyMap.SwipeShortcut(direction);
        if (_mode == InjectorMode.DryRun)
        {
            Log.Info($"Touch (uji): gesture 3 jari → {label}");
            return;
        }
        Log.Debug($"Gesture 3 jari → {label}");
        var batch = new Native.Input[keys.Length * 2];
        var idx = 0;
        foreach (var k in keys) batch[idx++] = KeyInput(k, down: true);
        for (var i = keys.Length - 1; i >= 0; i--) batch[idx++] = KeyInput(keys[i], down: false);
        Send(batch);
    }

    private void TypeText(InputTextPayload payload)
    {
        if (_mode == InjectorMode.Off) return;
        if (_mode == InjectorMode.DryRun)
        {
            Log.Info($"Touch (uji): ketik {System.Text.Encoding.UTF8.GetByteCount(payload.Text)} byte{(payload.SubmitEnter ? " + Enter" : "")}");
            return;
        }
        foreach (var segment in InputMapping.SplitTextSegments(payload.Text))
        {
            switch (segment)
            {
                case TextSegment.Text chunk:
                    SendUnicodeText(chunk.Value);
                    break;
                case TextSegment.ReturnKey:
                    PressKey(new WindowsKey(WindowsKeyMap.VkReturn));
                    break;
            }
            Thread.Sleep(2);
        }
        if (payload.SubmitEnter) PressKey(new WindowsKey(WindowsKeyMap.VkReturn));
    }

    private void PressSpecialKey(SpecialKey key)
    {
        if (_mode == InjectorMode.Off) return;
        if (_mode == InjectorMode.DryRun)
        {
            Log.Info($"Touch (uji): tombol {key}");
            return;
        }
        PressKey(WindowsKeyMap.FromSpecialKey(key));
    }

    private void HardwareKey(InputHardwareKeyPayload key)
    {
        if (_mode == InjectorMode.Off) return;
        if (WindowsKeyMap.FromMacKeyCode(key.KeyCode) is not { } mapped) return;
        if (key.Down) _heldMacKeys.Add(key.KeyCode);
        else _heldMacKeys.Remove(key.KeyCode);

        if (_mode == InjectorMode.DryRun)
        {
            if (!key.IsRepeat) Log.Info($"Touch (uji): keyboard fisik {(key.Down ? "tekan" : "lepas")} {(key.IsCharacterKey ? "karakter" : $"kode {key.KeyCode}")}");
            return;
        }
        Send([KeyInput(mapped, key.Down)]);
    }

    private void FinishOpenGestures()
    {
        if (_pressed is { } held)
        {
            _pressed = null;
            SendMouseButton(held == PointerButton.Left ? Native.MouseEventLeftUp : Native.MouseEventRightUp, _lastPoint);
        }
        _inScroll = false;
        _wheel.Reset();
        _trackedSwipe = null;
    }

    private void ReleaseHeldKeys()
    {
        if (_heldMacKeys.Count == 0) return;
        var keys = _heldMacKeys.ToArray();
        _heldMacKeys.Clear();
        if (_mode != InjectorMode.Post) return;
        foreach (var code in keys)
        {
            if (WindowsKeyMap.FromMacKeyCode(code) is { } mapped) Send([KeyInput(mapped, down: false)]);
        }
    }

    private void ReleaseRawButtons()
    {
        var held = _rawButtons;
        _rawButtons = MouseButtons.None;
        if (held == MouseButtons.None) return;
        var point = _hasRawCursor ? _rawCursor : _lastPoint;
        foreach (var button in InputMouseRelPayload.AllButtons)
        {
            if (held.HasFlag(button)) SendRawButton(button, down: false, point);
        }
        _hasRawCursor = false;
    }

    private void ScheduleTextFocusCheck()
    {
        var seq = Interlocked.Increment(ref _focusCheckSeq);
        _focusTimer?.Dispose();
        _focusTimer = new Timer(_ => Post(() =>
        {
            if (seq != _focusCheckSeq || _mode != InjectorMode.Post) return;
            if (IsFocusedControlEditable()) TextInputFocused?.Invoke();
        }), null, TimeSpan.FromMilliseconds(90), Timeout.InfiniteTimeSpan);
    }

    private static unsafe bool IsFocusedControlEditable()
    {
        var info = new Native.GuiThreadInfo { Size = (uint)Marshal.SizeOf<Native.GuiThreadInfo>() };
        if (!Native.GetGUIThreadInfo(0, ref info)) return false;
        if ((info.Flags & Native.GuiCaretBlinking) != 0 && info.HwndCaret != 0) return true;
        if (info.HwndFocus == 0) return false;
        var buffer = stackalloc char[128];
        var len = Native.GetClassNameW(info.HwndFocus, buffer, 128);
        if (len <= 0) return false;
        var className = new ReadOnlySpan<char>(buffer, len);
        return className.Contains("Edit", StringComparison.OrdinalIgnoreCase)
            || className.Contains("RichEdit", StringComparison.OrdinalIgnoreCase)
            || className.Contains("TextBox", StringComparison.OrdinalIgnoreCase)
            || className.Contains("Scintilla", StringComparison.OrdinalIgnoreCase);
    }

    private void PressKey(WindowsKey key) => Send([KeyInput(key, down: true), KeyInput(key, down: false)]);

    private void SendUnicodeText(string text)
    {
        if (text.Length == 0) return;
        var inputs = new Native.Input[text.Length * 2];
        var idx = 0;
        foreach (var ch in text)
        {
            inputs[idx++] = new Native.Input
            {
                Type = Native.InputKeyboard,
                U = new Native.InputUnion
                {
                    Keyboard = new Native.KeybdInput { Scan = ch, Flags = Native.KeyEventUnicode, ExtraInfo = EventMarker },
                },
            };
            inputs[idx++] = new Native.Input
            {
                Type = Native.InputKeyboard,
                U = new Native.InputUnion
                {
                    Keyboard = new Native.KeybdInput { Scan = ch, Flags = Native.KeyEventUnicode | Native.KeyEventKeyUp, ExtraInfo = EventMarker },
                },
            };
        }
        Send(inputs);
    }

    private static Native.Input KeyInput(WindowsKey key, bool down)
    {
        var scan = (ushort)Native.MapVirtualKeyW(key.VirtualKey, Native.MapVkToVsc);
        var flags = (key.Extended ? Native.KeyEventExtendedKey : 0u) | (down ? 0u : Native.KeyEventKeyUp);
        return new Native.Input
        {
            Type = Native.InputKeyboard,
            U = new Native.InputUnion
            {
                Keyboard = new Native.KeybdInput { Vk = key.VirtualKey, Scan = scan, Flags = flags, ExtraInfo = EventMarker },
            },
        };
    }

    private void SendMouseMove(PointD point)
    {
        if (_mode != InjectorMode.Post) return;
        var (dx, dy) = ToVirtualAbsolute(point);
        Send([new Native.Input
        {
            Type = Native.InputMouse,
            U = new Native.InputUnion
            {
                Mouse = new Native.MouseInput
                {
                    Dx = dx,
                    Dy = dy,
                    Flags = Native.MouseEventMove | Native.MouseEventAbsolute | Native.MouseEventVirtualDesk,
                    ExtraInfo = EventMarker,
                },
            },
        }]);
    }

    private void SendMouseButton(uint flag, PointD point, uint mouseData = 0)
    {
        if (_mode != InjectorMode.Post) return;
        var (dx, dy) = ToVirtualAbsolute(point);
        Send([new Native.Input
        {
            Type = Native.InputMouse,
            U = new Native.InputUnion
            {
                Mouse = new Native.MouseInput
                {
                    Dx = dx,
                    Dy = dy,
                    MouseData = mouseData,
                    Flags = flag | Native.MouseEventMove | Native.MouseEventAbsolute | Native.MouseEventVirtualDesk,
                    ExtraInfo = EventMarker,
                },
            },
        }]);
    }

    private void SendRawButton(MouseButtons button, bool down, PointD point)
    {
        var (flag, data) = button switch
        {
            MouseButtons.Left => (down ? Native.MouseEventLeftDown : Native.MouseEventLeftUp, 0u),
            MouseButtons.Right => (down ? Native.MouseEventRightDown : Native.MouseEventRightUp, 0u),
            MouseButtons.Middle => (down ? Native.MouseEventMiddleDown : Native.MouseEventMiddleUp, 0u),
            MouseButtons.Back => (down ? Native.MouseEventXDown : Native.MouseEventXUp, Native.XButton1),
            _ => (down ? Native.MouseEventXDown : Native.MouseEventXUp, Native.XButton2),
        };
        SendMouseButton(flag, point, data);
    }

    private void SendWheel(int wheelV, int wheelH)
    {
        if (_mode != InjectorMode.Post) return;
        if (wheelV != 0 && wheelH != 0)
        {
            Send([
                WheelInput(Native.MouseEventWheel, wheelV),
                WheelInput(Native.MouseEventHWheel, wheelH),
            ]);
        }
        else if (wheelV != 0)
        {
            Send([WheelInput(Native.MouseEventWheel, wheelV)]);
        }
        else if (wheelH != 0)
        {
            Send([WheelInput(Native.MouseEventHWheel, wheelH)]);
        }
    }

    private static Native.Input WheelInput(uint flag, int delta) => new()
    {
        Type = Native.InputMouse,
        U = new Native.InputUnion
        {
            Mouse = new Native.MouseInput { MouseData = unchecked((uint)delta), Flags = flag, ExtraInfo = EventMarker },
        },
    };

    private unsafe void Send(ReadOnlySpan<Native.Input> inputs)
    {
        if (_mode != InjectorMode.Post || inputs.IsEmpty) return;
        fixed (Native.Input* ptr = inputs)
        {
            var sent = Native.SendInput((uint)inputs.Length, ptr, sizeof(Native.Input));
            if (sent == 0)
            {
                var error = Marshal.GetLastPInvokeError();
                if (error == Native.ErrorAccessDenied && !_warnedAccessDenied)
                {
                    _warnedAccessDenied = true;
                    Log.Warn("Windows menolak input ke jendela Administrator/UAC. Jalankan aplikasi target biasa atau jalankan RevDesk sebagai Administrator.");
                }
                else if (error != Native.ErrorAccessDenied)
                {
                    Log.Debug($"SendInput gagal (error {error}).");
                }
            }
        }
    }

    private PointD MapAbsolute(ushort x, ushort y, RectD bounds)
    {
        if (_target is { } target)
        {
            return target.ToDesktop(new PointD(
                x / InputMapping.FullScale * _videoWidth,
                y / InputMapping.FullScale * _videoHeight));
        }
        return InputMapping.Point(x, y, bounds);
    }

    private RectD TargetBounds() => _target?.DesktopBounds ?? new RectD(0, 0, _videoWidth, _videoHeight);

    private PointD CurrentCursor(RectD fallback, bool preferLast)
    {
        if (preferLast && _hasLastPoint) return _lastPoint;
        if (_mode == InjectorMode.Post && Native.GetCursorPos(out var pt)) return new PointD(pt.X, pt.Y);
        if (_hasLastPoint) return _lastPoint;
        return new PointD(fallback.X + fallback.Width / 2, fallback.Y + fallback.Height / 2);
    }

    private static (int AbsX, int AbsY) ToVirtualAbsolute(PointD point)
    {
        var vx = Native.GetSystemMetrics(Native.SmXVirtualScreen);
        var vy = Native.GetSystemMetrics(Native.SmYVirtualScreen);
        var vw = Native.GetSystemMetrics(Native.SmCxVirtualScreen);
        var vh = Native.GetSystemMetrics(Native.SmCyVirtualScreen);
        return VirtualDesktopCoords.ToAbsolute(point.X, point.Y, vx, vy, vw, vh);
    }

    private static unsafe IReadOnlyList<RectD> OnlineDisplayBounds(RectD fallback)
    {
        var list = _monitorRects ??= [];
        list.Clear();
        Native.EnumDisplayMonitors(0, 0, &CollectMonitor, 0);
        return list.Count > 0 ? list.ToArray() : [fallback];
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static unsafe int CollectMonitor(nint hMonitor, nint hdc, Native.Rect* rect, nint data)
    {
        if (rect is not null && rect->Right > rect->Left && rect->Bottom > rect->Top)
        {
            (_monitorRects ??= []).Add(new RectD(rect->Left, rect->Top, rect->Right - rect->Left, rect->Bottom - rect->Top));
        }
        return 1;
    }
}
