using System.Collections.Concurrent;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// Synthetic NV12 frames (a moving bright bar over a gradient with fine stripes), the same picture
/// the Mac host sends with --test-pattern and its encoder self-test. No screen content is involved.
/// </summary>
public static class TestPattern
{
    public const int PoolCount = 120;
    private const int BarHalfWidth = 40;

    /// <summary>The reference renderer: one whole frame, pixel by pixel.</summary>
    public static byte[] RenderFrame(int width, int height, int index, int count)
    {
        var data = new byte[width * height * 3 / 2];
        var barX = index * width / Math.Max(count, 1);
        for (var y = 0; y < height; y++)
        {
            var row = y * width;
            for (var x = 0; x < width; x++)
            {
                var value = 16 + (x + y) * 200 / (width + height);
                if (Math.Abs(x - barX) < BarHalfWidth) value = 235;
                if (y % 16 < 2 && x % 7 == 0) value = 40;
                data[row + x] = (byte)value;
            }
        }
        data.AsSpan(width * height).Fill(128);
        return data;
    }

    /// <summary>
    /// Fast frames: the static background is drawn once, each frame copies it and paints the bar.
    /// Buffers come back to a small pool when the last holder disposes the frame.
    /// </summary>
    public sealed class Renderer(int width, int height, int count = PoolCount)
    {
        private readonly byte[] _background = RenderFrame(width, height, index: -width, count: Math.Max(count, 1));
        private readonly ConcurrentBag<byte[]> _free = [];

        public int Width => width;

        public int Height => height;

        public Nv12Frame Frame(int index)
        {
            var data = _free.TryTake(out var recycled) ? recycled : new byte[_background.Length];
            _background.CopyTo(data, 0);
            var barX = index * width / Math.Max(count, 1);
            var from = Math.Max(0, barX - BarHalfWidth + 1);
            var to = Math.Min(width - 1, barX + BarHalfWidth - 1);
            for (var y = 0; y < height; y++)
            {
                var row = y * width;
                var striped = y % 16 < 2;
                for (var x = from; x <= to; x++)
                {
                    data[row + x] = striped && x % 7 == 0 ? (byte)40 : (byte)235;
                }
            }
            return new Nv12Frame(width, height, data, _free.Add);
        }
    }
}

/// <summary>Feeds test-pattern frames at the stream's rate, as if they had been captured.</summary>
public sealed class TestPatternSource(int width, int height, int fps) : IFrameSource
{
    private readonly TestPattern.Renderer _renderer = new(width, height);
    private QueueTimer? _timer;
    private int _fps = fps;
    private int _index;

    public string Description => $"pola uji {width}x{height}";

    /// <summary>Touches map onto the video itself (the dry-run log shows video pixels).</summary>
    public DisplayTarget? Target { get; } = new DisplayTarget(new RectD(0, 0, width, height), new RectD(0, 0, width, height));

    public event Action<string>? Stopped
    {
        add { }
        remove { }
    }

    public void Start(SerialQueue queue, Action<VideoFrame> onFrame)
    {
        _timer?.Cancel();
        _timer = queue.CreateTimer(() =>
        {
            _index = (_index + 1) % TestPattern.PoolCount;
            onFrame(_renderer.Frame(_index));
        });
        _timer.Schedule(TimeSpan.Zero, Interval(_fps));
    }

    public void Stop()
    {
        _timer?.Cancel();
        _timer = null;
    }

    public void UpdateFps(int fps)
    {
        _fps = fps;
        _timer?.Schedule(Interval(fps), Interval(fps));
    }

    public void Dispose() => Stop();

    private static TimeSpan Interval(int fps) => TimeSpan.FromTicks(TimeSpan.TicksPerSecond / Math.Max(fps, 1));
}
