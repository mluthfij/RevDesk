using System.Diagnostics;
using System.Text;
using TabMon.Core;

namespace TabMon.Host;

public abstract record TunnelState
{
    public sealed record Stopped : TunnelState;

    public sealed record Starting : TunnelState;

    public sealed record Ready(string Url) : TunnelState;

    public sealed record Failed(string Message) : TunnelState;
}

/// <summary>
/// Manages a local <c>cloudflared</c> child process for Quick Tunnels and Named Tunnels.
/// Tokens are passed strictly via the <c>TUNNEL_TOKEN</c> environment variable, never CLI args or logs.
/// </summary>
public sealed class CloudflareTunnelManager : IDisposable
{
    private static readonly TimeSpan QuickTunnelTimeout = TimeSpan.FromSeconds(30);
    private static readonly TimeSpan InitialRestartDelay = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan MaxRestartDelay = TimeSpan.FromSeconds(60);

    private readonly Lock _gate = new();
    private readonly StringBuilder _outputBuffer = new();
    private Process? _process;
    private CancellationTokenSource? _runCts;
    private Timer? _timeoutTimer;
    private Timer? _restartTimer;
    private ushort? _recoveryPort;
    private TimeSpan _restartDelay = InitialRestartDelay;
    private bool _reportedReady;
    private bool _stopping = true;

    public event Action<TunnelState>? StateChanged;

    public static string? FindBinary()
    {
        var binaryName = OperatingSystem.IsWindows() ? "cloudflared.exe" : "cloudflared";
        List<string> candidates = [];
        if (OperatingSystem.IsWindows())
        {
            if (Environment.GetEnvironmentVariable("ProgramFiles") is { Length: > 0 } pf)
            {
                candidates.Add(Path.Combine(pf, "cloudflared", binaryName));
            }
            if (Environment.GetEnvironmentVariable("ProgramFiles(x86)") is { Length: > 0 } pf86)
            {
                candidates.Add(Path.Combine(pf86, "cloudflared", binaryName));
            }
            if (Environment.GetEnvironmentVariable("LOCALAPPDATA") is { Length: > 0 } local)
            {
                candidates.Add(Path.Combine(local, "Microsoft", "WinGet", "Links", binaryName));
            }
        }
        else
        {
            candidates.Add("/opt/homebrew/bin/cloudflared");
            candidates.Add("/usr/local/bin/cloudflared");
        }
        if (Environment.GetEnvironmentVariable("PATH") is { Length: > 0 } pathEnv)
        {
            foreach (var dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                candidates.Add(Path.Combine(dir, binaryName));
            }
        }
        foreach (var path in candidates)
        {
            if (File.Exists(path)) return path;
        }
        return null;
    }

    public void Start(TunnelMode mode, ushort localPort, string? token, bool recoverQuickTunnel = false)
    {
        lock (_gate)
        {
            StopLocked();
            _stopping = false;
            _recoveryPort = (mode is TunnelMode.Quick && recoverQuickTunnel) ? localPort : null;
            _restartDelay = InitialRestartDelay;
            StartLocked(mode, localPort, token);
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            StopLocked();
        }
        Emit(new TunnelState.Stopped());
    }

    public void Dispose()
    {
        lock (_gate)
        {
            StopLocked();
        }
    }

    private void StartLocked(TunnelMode mode, ushort localPort, string? token)
    {
        _reportedReady = false;
        _outputBuffer.Clear();

        switch (mode)
        {
            case TunnelMode.Off:
                Emit(new TunnelState.Stopped());
                return;
            case TunnelMode.Manual manual:
                if (TunnelConfig.ParseTunnelUrl(manual.Url) is { } endpoint)
                {
                    Emit(new TunnelState.Ready(endpoint.UrlString));
                }
                else
                {
                    Emit(new TunnelState.Failed("Invalid tunnel URL (use wss://...)."));
                }
                return;
        }

        var binary = FindBinary();
        if (binary is null)
        {
            var hint = OperatingSystem.IsWindows()
                ? "Install it with: winget install Cloudflare.cloudflared"
                : "Install it with: brew install cloudflared";
            Emit(new TunnelState.Failed($"cloudflared not installed. {hint}"));
            return;
        }

        var psi = new ProcessStartInfo
        {
            FileName = binary,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };

        switch (mode)
        {
            case TunnelMode.Quick:
                psi.ArgumentList.Add("tunnel");
                psi.ArgumentList.Add("--no-autoupdate");
                psi.ArgumentList.Add("--url");
                psi.ArgumentList.Add($"http://127.0.0.1:{localPort}");
                break;
            case TunnelMode.NamedToken:
                var trimmed = token?.Trim();
                if (string.IsNullOrEmpty(trimmed))
                {
                    Emit(new TunnelState.Failed("CLOUDFLARED_TUNNEL_TOKEN is required for a Named Tunnel."));
                    return;
                }
                psi.Environment["TUNNEL_TOKEN"] = trimmed;
                psi.ArgumentList.Add("tunnel");
                psi.ArgumentList.Add("--no-autoupdate");
                psi.ArgumentList.Add("run");
                break;
            case TunnelMode.NamedConfig named:
                psi.ArgumentList.Add("tunnel");
                psi.ArgumentList.Add("--no-autoupdate");
                psi.ArgumentList.Add("run");
                psi.ArgumentList.Add(named.Name);
                break;
            default:
                return;
        }

        var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
        var cts = new CancellationTokenSource();
        proc.OutputDataReceived += (_, e) => { if (e.Data is not null) ConsumeOutput(proc, e.Data, mode); };
        proc.ErrorDataReceived += (_, e) => { if (e.Data is not null) ConsumeOutput(proc, e.Data, mode); };
        proc.Exited += (_, _) => HandleExit(proc);

        try
        {
            if (!proc.Start())
            {
                proc.Dispose();
                cts.Dispose();
                FailOrRecoverLocked("Failed to launch cloudflared.");
                return;
            }
            proc.BeginOutputReadLine();
            proc.BeginErrorReadLine();
        }
        catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception or IOException)
        {
            proc.Dispose();
            cts.Dispose();
            FailOrRecoverLocked($"Failed to run cloudflared: {e.Message}");
            return;
        }

        _process = proc;
        _runCts = cts;
        Log.Info($"cloudflared (mode: {Describe(mode)}, target: 127.0.0.1:{localPort}).");
        Emit(new TunnelState.Starting());

        if (mode is TunnelMode.Quick)
        {
            _timeoutTimer?.Dispose();
            _timeoutTimer = new Timer(_ =>
            {
                lock (_gate)
                {
                    if (_stopping || !ReferenceEquals(_process, proc) || _reportedReady) return;
                    StopProcessLocked();
                    FailOrRecoverLocked("Quick Tunnel did not connect within 30 seconds. Check the internet connection.");
                }
            }, null, QuickTunnelTimeout, Timeout.InfiniteTimeSpan);
        }
    }

    private void StopLocked()
    {
        _stopping = true;
        _recoveryPort = null;
        _restartTimer?.Dispose();
        _restartTimer = null;
        StopProcessLocked();
    }

    private void StopProcessLocked()
    {
        _timeoutTimer?.Dispose();
        _timeoutTimer = null;
        _runCts?.Cancel();
        _runCts?.Dispose();
        _runCts = null;
        var proc = _process;
        _process = null;
        if (proc is null) return;
        try
        {
            if (!proc.HasExited) proc.Kill(entireProcessTree: true);
        }
        catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception)
        {
        }
        finally
        {
            proc.Dispose();
        }
    }

    private void ConsumeOutput(Process source, string line, TunnelMode mode)
    {
        TunnelState? ready = null;
        lock (_gate)
        {
            if (_stopping || !ReferenceEquals(_process, source) || _reportedReady) return;
            _outputBuffer.AppendLine(line);
            if (_outputBuffer.Length > 16_384)
            {
                _outputBuffer.Remove(0, _outputBuffer.Length - 8_192);
            }
            var text = _outputBuffer.ToString();
            switch (mode)
            {
                case TunnelMode.Quick:
                    // Wait until the edge connection is registered before exposing/registering the URL.
                    if (TunnelConfig.ParseQuickTunnelUrl(text) is { } url &&
                        text.Contains("Registered tunnel connection", StringComparison.Ordinal))
                    {
                        _reportedReady = true;
                        _restartDelay = InitialRestartDelay;
                        _timeoutTimer?.Dispose();
                        _timeoutTimer = null;
                        Log.Info($"Cloudflare Quick Tunnel ready: {url}");
                        ready = new TunnelState.Ready(url);
                    }
                    break;
                case TunnelMode.NamedToken or TunnelMode.NamedConfig:
                    if (text.Contains("Registered tunnel connection", StringComparison.Ordinal))
                    {
                        _reportedReady = true;
                        _restartDelay = InitialRestartDelay;
                        _timeoutTimer?.Dispose();
                        _timeoutTimer = null;
                        Log.Info("Cloudflare Named Tunnel connected to the Cloudflare edge.");
                        ready = new TunnelState.Ready("Named Tunnel active");
                    }
                    break;
            }
        }
        if (ready is not null) Emit(ready);
    }

    private void HandleExit(Process finished)
    {
        int code;
        try
        {
            code = finished.ExitCode;
        }
        catch (InvalidOperationException)
        {
            code = -1;
        }
        lock (_gate)
        {
            if (_stopping || !ReferenceEquals(_process, finished)) return;
            _timeoutTimer?.Dispose();
            _timeoutTimer = null;
            _process = null;
            finished.Dispose();
            FailOrRecoverLocked($"cloudflared stopped (code {code}). Check the network connection and tunnel configuration.");
        }
    }

    private void FailOrRecoverLocked(string message)
    {
        if (_recoveryPort is not { } port || _stopping)
        {
            Emit(new TunnelState.Failed(message));
            return;
        }
        var delay = _restartDelay;
        _restartDelay = TimeSpan.FromSeconds(Math.Min(delay.TotalSeconds * 2, MaxRestartDelay.TotalSeconds));
        Emit(new TunnelState.Failed($"{message} Retrying in {(int)delay.TotalSeconds} s."));
        _restartTimer?.Dispose();
        _restartTimer = new Timer(_ =>
        {
            lock (_gate)
            {
                if (_stopping) return;
                _restartTimer = null;
                StartLocked(new TunnelMode.Quick(), port, null);
            }
        }, null, delay, Timeout.InfiniteTimeSpan);
    }

    private static string Describe(TunnelMode mode) => mode switch
    {
        TunnelMode.Quick => "quick",
        TunnelMode.NamedToken => "named-token",
        TunnelMode.NamedConfig named => $"named:{named.Name}",
        TunnelMode.Manual => "manual",
        _ => "off",
    };

    private void Emit(TunnelState state) => StateChanged?.Invoke(state);
}
