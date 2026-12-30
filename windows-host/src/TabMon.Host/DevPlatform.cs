using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// The host on a developer machine (macOS, Linux, or Windows without the native layer): libx264
/// through ffmpeg, no screen capture (--test-pattern only), touches only described in the log, and
/// Bonjour through the dns-sd tool where it exists.
/// </summary>
public sealed class DevHostPlatform : IHostPlatform
{
    public string Name => $"{System.Runtime.InteropServices.RuntimeInformation.OSDescription} (dev)";

    public bool InputPermitted => false;

    public bool CanCaptureScreen => false;

    public bool SupportsSystemAudio => false;

    public IVideoEncoder CreateEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame) => new FfmpegEncoder(settings, onFrame);

    public IFrameSource? CreateScreenCapture(int width, int height, int fps) => null;

    public IInputInjector CreateInputInjector(int videoWidth, int videoHeight) => new DryRunInputInjector(videoWidth, videoHeight);

    public IServiceAdvertiser? CreateAdvertiser() => DnsSdAdvertiser.IsAvailable ? new DnsSdAdvertiser() : null;

    public void SetDisplayKeepAwake(bool keepAwake)
    {
    }

    public IDisposable? ConfigureVideoSocket(Socket socket, IPEndPoint destination) => null;
}

/// <summary>Describes touches in the log instead of sending them (--test-pattern, and dev machines).</summary>
public sealed class DryRunInputInjector(int videoWidth, int videoHeight) : IInputInjector
{
    private const string Prefix = "Sentuhan (uji, tidak dikirim ke sistem): ";
    private InjectorMode _mode = InjectorMode.Off;
    private DisplayTarget? _target;
    private int _moves;

    public event Action? TextInputFocused
    {
        add { }
        remove { }
    }

    public void SetMode(InjectorMode mode) => _mode = mode;

    public void SetTarget(DisplayTarget? target) => _target = target;

    public void Reset() => _moves = 0;

    public void Handle(InputPointerPayload pointer)
    {
        switch (pointer.Action)
        {
            case PointerAction.Move:
                if (++_moves % 30 == 0) Say($"geser ke {Describe(pointer.X, pointer.Y)}");
                break;
            case PointerAction.Down or PointerAction.DownHere or PointerAction.DownDragHere:
                Say($"tekan {Name(pointer.Button)} di {(pointer.Action == PointerAction.Down ? Describe(pointer.X, pointer.Y) : "posisi kursor")}");
                break;
            case PointerAction.Up or PointerAction.UpHere:
                Say($"lepas {Name(pointer.Button)}");
                break;
        }
    }

    public void Handle(InputScrollPayload scroll)
    {
        if (scroll.Phase is ScrollPhase.Began or ScrollPhase.BeganAtCursor or ScrollPhase.Ended or ScrollPhase.MomentumEnded)
        {
            Say($"scroll {scroll.Phase} ({scroll.Dx}, {scroll.Dy})");
        }
    }

    public void Handle(InputSwipePayload swipe) => Say($"geser {swipe.Fingers} jari ke {swipe.Direction}");

    public void Handle(InputSwipeTrackPayload track)
    {
        if (track.Phase != SwipeTrackPhase.Changed) Say($"geser terlacak {track.Axis} {track.Phase}, jarak {track.Travel}");
    }

    public void Handle(InputMoveRelPayload moveRel)
    {
        if (++_moves % 30 == 0) Say($"trackpad ({moveRel.Dx}, {moveRel.Dy})");
    }

    public void Handle(InputTextPayload text) =>
        Say($"ketik {System.Text.Encoding.UTF8.GetByteCount(text.Text)} byte{(text.SubmitEnter ? " + Return" : "")}");

    public void Handle(InputKeyPayload key) => Say($"tombol {key.Key}");

    public void Handle(InputHardwareKeyPayload key)
    {
        if (!key.IsRepeat) Say($"keyboard fisik {(key.Down ? "tekan" : "lepas")} kode {key.KeyCode} {key.Modifiers}");
    }

    public void Handle(InputMouseRelPayload mouse)
    {
        if (++_moves % 30 == 0 || mouse.WheelV != 0 || mouse.WheelH != 0) Say($"mouse fisik ({mouse.Dx}, {mouse.Dy}) tombol {mouse.Buttons}");
    }

    private void Say(string message)
    {
        if (_mode == InjectorMode.DryRun) Log.Info(Prefix + message);
    }

    private string Describe(ushort x, ushort y)
    {
        var bounds = _target?.DesktopBounds ?? new RectD(0, 0, videoWidth, videoHeight);
        var p = InputMapping.Point(x, y, bounds);
        return string.Create(CultureInfo.InvariantCulture, $"({p.X:0}, {p.Y:0})");
    }

    private static string Name(PointerButton button) => button == PointerButton.Left ? "kiri" : "kanan";
}

/// <summary>Bonjour through Apple's dns-sd tool (macOS, or Windows with Bonjour for Windows) for dev runs.</summary>
public sealed class DnsSdAdvertiser : IServiceAdvertiser
{
    private Process? _process;

    public static bool IsAvailable => Locate() is not null;

    public void Start(string name, string serviceType, ushort port, IReadOnlyDictionary<string, string> txt)
    {
        Stop();
        var tool = Locate() ?? throw new InvalidOperationException("dns-sd tidak ditemukan");
        var info = new ProcessStartInfo(tool)
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (var argument in new[] { "-R", name, serviceType, "local", port.ToString(CultureInfo.InvariantCulture) }) info.ArgumentList.Add(argument);
        foreach (var (key, value) in txt) info.ArgumentList.Add($"{key}={value}");
        var process = Process.Start(info) ?? throw new InvalidOperationException("dns-sd gagal dijalankan");
        process.OutputDataReceived += (_, e) =>
        {
            if (e.Data is { } line && line.Contains("Got a reply", StringComparison.Ordinal)) Log.Info($"Bonjour aktif: \"{name}\" ({serviceType}, port {port})");
        };
        process.ErrorDataReceived += (_, e) =>
        {
            if (!string.IsNullOrWhiteSpace(e.Data)) Log.Warn($"dns-sd: {e.Data}");
        };
        process.BeginOutputReadLine();
        process.BeginErrorReadLine();
        _process = process;
    }

    public void Stop()
    {
        var process = _process;
        _process = null;
        if (process is null) return;
        try
        {
            if (!process.HasExited) process.Kill();
            process.WaitForExit(500);
        }
        catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception)
        {
        }
        process.Dispose();
    }

    public void Dispose() => Stop();

    private static string? Locate()
    {
        if (OperatingSystem.IsMacOS()) return File.Exists("/usr/bin/dns-sd") ? "/usr/bin/dns-sd" : null;
        if (OperatingSystem.IsWindows())
        {
            var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
            var candidate = Path.Combine(system, "dns-sd.exe");
            return File.Exists(candidate) ? candidate : null;
        }
        return null;
    }
}
