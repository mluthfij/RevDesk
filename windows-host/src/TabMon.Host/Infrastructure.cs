using System.Diagnostics;
using System.Globalization;

namespace TabMon.Host;

/// <summary>
/// Minimal timestamped logger. Logs only status and numeric metrics: never screen content, and never
/// the PIN (the startup banner is the one place it is shown).
/// </summary>
public static class Log
{
    private static readonly Lock Gate = new();

    public static bool Verbose { get; set; }

    /// <summary>Optional sink for the tray app's log window (already formatted lines, no PIN).</summary>
    public static Action<string>? Handler { get; set; }

    public static void Info(string message) => Write("INFO ", message, Console.Out);

    public static void Warn(string message) => Write("WARN ", message, Console.Error);

    public static void Error(string message) => Write("ERROR", message, Console.Error);

    public static void Debug(string message)
    {
        if (Verbose) Write("DEBUG", message, Console.Out);
    }

    private static void Write(string level, string message, TextWriter stream)
    {
        var line = $"{DateTime.Now.ToString("HH:mm:ss.fff", CultureInfo.InvariantCulture)} {level} {message}";
        Action<string>? sink;
        lock (Gate)
        {
            stream.WriteLine(line);
            stream.Flush();
            sink = Handler;
        }
        sink?.Invoke(line);
    }
}

/// <summary>
/// A serial work queue on one dedicated thread, with timers that run on it (the C# counterpart of a
/// serial DispatchQueue plus DispatchSourceTimer). Everything posted runs in order, one at a time.
/// </summary>
public sealed class SerialQueue : IDisposable
{
    // A plain object, not System.Threading.Lock: the queue thread sleeps with Monitor.Wait on it.
    private readonly object _gate = new();
    private readonly Queue<Action> _work = new();
    private readonly PriorityQueue<(QueueTimer Timer, int Version), long> _timers = new();
    private readonly Thread _thread;
    private bool _disposed;

    public SerialQueue(string name, ThreadPriority priority = ThreadPriority.Normal)
    {
        Name = name;
        _thread = new Thread(Run) { IsBackground = true, Name = name, Priority = priority };
        _thread.Start();
    }

    public string Name { get; }

    public bool IsCurrent => Thread.CurrentThread == _thread;

    public void Post(Action action)
    {
        lock (_gate)
        {
            if (_disposed) return;
            _work.Enqueue(action);
            Monitor.Pulse(_gate);
        }
    }

    /// <summary>Runs the action on the queue and waits for it (inline when already on the queue).</summary>
    public void Send(Action action)
    {
        if (IsCurrent)
        {
            action();
            return;
        }
        using var done = new ManualResetEventSlim();
        Exception? failure = null;
        Post(() =>
        {
            try
            {
                action();
            }
            catch (Exception e)
            {
                failure = e;
            }
            finally
            {
                done.Set();
            }
        });
        if (!done.Wait(TimeSpan.FromSeconds(10))) throw new TimeoutException($"{Name}: Send timed out");
        if (failure is not null) throw new InvalidOperationException($"{Name}: {failure.Message}", failure);
    }

    public T Send<T>(Func<T> func)
    {
        T result = default!;
        // A block body: "() => result = func()" would bind to this overload again and recurse.
        Send(() => { result = func(); });
        return result;
    }

    public void PostAfter(TimeSpan delay, Action action)
    {
        var timer = CreateTimer(action);
        timer.Schedule(delay);
    }

    public QueueTimer CreateTimer(Action action) => new(this, action);

    internal void Arm(QueueTimer timer, int version, long dueTimestamp)
    {
        lock (_gate)
        {
            if (_disposed) return;
            _timers.Enqueue((timer, version), dueTimestamp);
            Monitor.Pulse(_gate);
        }
    }

    internal void Wake()
    {
        lock (_gate) Monitor.Pulse(_gate);
    }

    private void Run()
    {
        while (true)
        {
            Action? next = null;
            lock (_gate)
            {
                while (next is null)
                {
                    if (_disposed) return;
                    if (_work.Count > 0)
                    {
                        next = _work.Dequeue();
                        break;
                    }
                    if (_timers.TryPeek(out var item, out var due))
                    {
                        var now = Stopwatch.GetTimestamp();
                        if (due <= now)
                        {
                            _timers.Dequeue();
                            if (item.Timer.TryFire(item.Version, due, out var fire)) next = fire;
                            continue;
                        }
                        var waitMs = (int)Math.Ceiling((due - now) * 1000.0 / Stopwatch.Frequency);
                        Monitor.Wait(_gate, Math.Max(1, waitMs));
                    }
                    else
                    {
                        Monitor.Wait(_gate);
                    }
                }
            }
            try
            {
                next();
            }
            catch (Exception e)
            {
                Log.Error($"{Name}: {e.GetType().Name}: {e.Message}");
                Log.Debug(e.ToString());
            }
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            _disposed = true;
            Monitor.PulseAll(_gate);
        }
    }
}

/// <summary>A one-shot or repeating timer whose handler runs on its <see cref="SerialQueue"/>.</summary>
public sealed class QueueTimer
{
    private readonly SerialQueue _queue;
    private readonly Action _handler;
    private readonly Lock _gate = new();
    private int _version;
    private long _periodTicks;

    internal QueueTimer(SerialQueue queue, Action handler)
    {
        _queue = queue;
        _handler = handler;
    }

    /// <summary>(Re)arms the timer: fires once after delay, then every period when one is given.</summary>
    public void Schedule(TimeSpan delay, TimeSpan? period = null)
    {
        int version;
        lock (_gate)
        {
            version = ++_version;
            _periodTicks = period is { } p ? Math.Max(1, (long)(p.TotalSeconds * Stopwatch.Frequency)) : 0;
        }
        var due = Stopwatch.GetTimestamp() + (long)(Math.Max(0, delay.TotalSeconds) * Stopwatch.Frequency);
        _queue.Arm(this, version, due);
    }

    public void Cancel()
    {
        lock (_gate) _version++;
    }

    internal bool TryFire(int version, long due, out Action fire)
    {
        long period;
        lock (_gate)
        {
            if (version != _version)
            {
                fire = () => { };
                return false;
            }
            period = _periodTicks;
        }
        if (period > 0)
        {
            // Drift-free: the next due time follows the previous one, skipping missed ticks.
            var next = due + period;
            var now = Stopwatch.GetTimestamp();
            if (next <= now) next = now + period - (now - due) % period;
            _queue.Arm(this, version, next);
        }
        fire = _handler;
        return true;
    }
}

/// <summary>Growable byte buffer for stream reassembly (append at the end, consume from the front).</summary>
public sealed class ByteBuffer
{
    private byte[] _data = new byte[4_096];
    private int _start;
    private int _end;

    public int Count => _end - _start;

    public ReadOnlySpan<byte> Span => _data.AsSpan(_start, Count);

    public byte this[int index] => _data[_start + index];

    public void Append(ReadOnlySpan<byte> bytes)
    {
        if (_end + bytes.Length > _data.Length)
        {
            if (Count + bytes.Length <= _data.Length)
            {
                Buffer.BlockCopy(_data, _start, _data, 0, Count);
            }
            else
            {
                var bigger = new byte[Math.Max(_data.Length * 2, Count + bytes.Length)];
                Buffer.BlockCopy(_data, _start, bigger, 0, Count);
                _data = bigger;
            }
            _end = Count;
            _start = 0;
        }
        bytes.CopyTo(_data.AsSpan(_end));
        _end += bytes.Length;
    }

    public void Consume(int count)
    {
        _start += Math.Min(count, Count);
        if (_start == _end) _start = _end = 0;
    }

    public void Clear() => _start = _end = 0;
}
