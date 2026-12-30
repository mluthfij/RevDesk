using System.Collections.Concurrent;
using SharpGen.Runtime;
using TabMon.Core;
using TabMon.Host;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice.Mathematics;
using DxgiResult = Vortice.DXGI.ResultCode;

namespace TabMon.Windows;

/// <summary>
/// The primary monitor through Desktop Duplication: a frame whenever the screen or the cursor changed,
/// at most at the stream's fps (the session repeats the last one while nothing moves). The cursor is
/// drawn in (duplication leaves it out), and the image scaled, letterboxed and turned into NV12 on the
/// GPU, or on the CPU where the GPU has no video processor.
/// </summary>
internal sealed class DesktopDuplicationSource : IFrameSource
{
    private const int PoolCapacity = 6;
    private const int IdleWaitMs = 100;
    private const int RetryWaitMs = 250;
    private static readonly Format[] DuplicationFormats = [Format.B8G8R8A8_UNorm];

    private readonly D3DContext _d3d;
    private readonly string? _targetDeviceName;
    private readonly bool _isPrimary;
    private readonly bool _isVirtual;
    private readonly int _width;
    private readonly int _height;
    private readonly int _desktopWidth;
    private readonly int _desktopHeight;
    private readonly PixelRect _content;
    private readonly ConcurrentBag<byte[]> _cpuBuffers = [];
    private int _cpuFramesInFlight;
    private volatile int _fps;
    private volatile bool _running;
    private Thread? _thread;
    private SerialQueue? _queue;
    private Action<VideoFrame>? _onFrame;

    // Owned by the capture thread.
    private IDXGIOutput1? _output;
    private IDXGIOutputDuplication? _duplication;
    private nint _threadDesktop;
    private SourceRotation _rotation;
    private int _imageWidth;
    private int _imageHeight;
    private ID3D11Texture2D? _desktop;
    private ID3D11Texture2D? _composed;
    private ID3D11Texture2D? _cursorStaging;
    private ID3D11Texture2D? _cpuStaging;
    private int _cursorStagingWidth;
    private int _cursorStagingHeight;
    private Nv12TexturePool? _pool;
    private VideoProcessorConverter? _converter;
    private bool _cpuPath;
    private bool _needImage = true;
    private PointerShape? _pointerShape;
    private byte[] _pointerBuffer = new byte[64 * 64 * 4];
    private int _pointerX;
    private int _pointerY;
    private bool _pointerVisible;
    private string? _waitingFor;

    public DesktopDuplicationSource(D3DContext d3d, int width, int height, int fps, string? targetDeviceName = null)
    {
        _d3d = d3d;
        _width = width;
        _height = height;
        _fps = fps;
        using var output = D3DContext.FindOutput(d3d.Adapter, targetDeviceName)
            ?? D3DContext.FindPrimaryOutput(d3d.Adapter)
            ?? throw new InvalidOperationException("Monitor yang dipilih tidak lagi tersambung ke GPU ini.");
        var description = output.Description;
        var bounds = description.DesktopCoordinates;
        _desktopWidth = bounds.Right - bounds.Left;
        _desktopHeight = bounds.Bottom - bounds.Top;
        _content = PixelRect.From(DisplayTarget.Letterbox(_desktopWidth, _desktopHeight, width, height));
        MonitorName = description.DeviceName.TrimEnd('\0');
        _targetDeviceName = MonitorName;
        _isPrimary = bounds.Left == 0 && bounds.Top == 0;
        _isVirtual = DisplayManager.IsVirtualDisplayName(d3d.AdapterName) || DisplayManager.IsVirtualDisplayName(MonitorName);
        Target = new DisplayTarget(
            new RectD(bounds.Left, bounds.Top, _desktopWidth, _desktopHeight),
            new RectD(_content.X, _content.Y, _content.Width, _content.Height));
    }

    public string MonitorName { get; }

    public string Description
    {
        get
        {
            var mode = _isVirtual ? "virtual extended" : _isPrimary ? "primary/mirror" : "extended";
            return $"Desktop Duplication {MonitorName} {_desktopWidth}x{_desktopHeight} ({mode}, {_d3d.AdapterName})";
        }
    }

    public DisplayTarget? Target { get; }

    /// <summary>Frames converted on the CPU because the GPU has no usable video processor (known after the first frame).</summary>
    public bool UsesCpuConversion => _cpuPath;

    public event Action<string>? Stopped;

    public void Start(SerialQueue queue, Action<VideoFrame> onFrame)
    {
        if (_thread is not null) return;
        _queue = queue;
        _onFrame = onFrame;
        _running = true;
        _thread = new Thread(Run) { IsBackground = true, Name = "tabmon.capture", Priority = ThreadPriority.Highest };
        _thread.Start();
    }

    public void Stop()
    {
        _running = false;
        var thread = _thread;
        _thread = null;
        if (thread is not null && thread != Thread.CurrentThread) thread.Join(TimeSpan.FromSeconds(3));
    }

    public void UpdateFps(int fps) => _fps = fps;

    public void Dispose() => Stop();

    private void Run()
    {
        var taskIndex = 0u;
        var mmcss = Native.AvSetMmThreadCharacteristicsW("Capture", ref taskIndex);
        string? stopReason;
        try
        {
            stopReason = Loop();
        }
        catch (Exception e)
        {
            // Never take the host down from the capture thread: the session retries with a fresh capture.
            stopReason = $"rekam layar gagal ({e.GetType().Name}: {e.Message.Trim()})";
        }
        finally
        {
            _duplication?.Dispose();
            _duplication = null;
            _output?.Dispose();
            _output = null;
            DisposeResources();
            if (_threadDesktop != 0) Native.CloseDesktop(_threadDesktop);
            _threadDesktop = 0;
            if (mmcss != 0) Native.AvRevertMmThreadCharacteristics(mmcss);
        }
        if (stopReason is not null && _running)
        {
            _running = false;
            Stopped?.Invoke(stopReason);
        }
    }

    /// <summary>Captures until stopped (null) or until capture cannot go on here (the reason).</summary>
    private string? Loop()
    {
        long nextEmitNs = 0;
        var dirty = false;
        while (_running)
        {
            if (_duplication is null)
            {
                var (opened, fatal) = OpenDuplication();
                if (fatal is not null) return fatal;
                if (!opened)
                {
                    Thread.Sleep(RetryWaitMs);
                    continue;
                }
            }
            var intervalNs = 1_000_000_000L / Math.Max(1, _fps);
            var now = MonotonicClock.NowNs;
            var waitMs = dirty ? (uint)Math.Clamp((nextEmitNs - (long)now + 999_999) / 1_000_000, 0, IdleWaitMs) : IdleWaitMs;
            var result = _duplication!.AcquireNextFrame(waitMs, out var info, out var resource);
            if (result.Code == DxgiResult.WaitTimeout.Code)
            {
                resource?.Dispose();
            }
            else if (result.Failure)
            {
                resource?.Dispose();
                if (IsDeviceLost(result)) return "GPU direset atau dilepas";
                // ACCESS_LOST: a mode change, a desktop switch (UAC, lock screen) or a full-screen game.
                Log.Debug($"Desktop Duplication terputus ({result.Description.Trim()}); dibuka lagi.");
                _duplication.Dispose();
                _duplication = null;
                continue;
            }
            else
            {
                try
                {
                    var (changed, stop) = TakeFrame(info, resource);
                    if (stop is not null) return stop;
                    dirty |= changed;
                }
                finally
                {
                    resource?.Dispose();
                    _duplication.ReleaseFrame();
                }
            }
            if (!dirty || _desktop is null) continue;
            now = MonotonicClock.NowNs;
            if ((long)now < nextEmitNs) continue;
            if (Emit())
            {
                dirty = false;
                nextEmitNs = (long)now + intervalNs;
            }
            else
            {
                nextEmitNs = (long)now + 2_000_000; // every texture still in flight: try again shortly
            }
        }
        return null;
    }

    private (bool Opened, string? Fatal) OpenDuplication()
    {
        if (_d3d.IsLost) return (false, "GPU direset atau dilepas");
        AttachToInputDesktop();
        _output ??= D3DContext.FindOutput(_d3d.Adapter, _targetDeviceName);
        if (_output is null) return (false, "monitor yang dipilih pindah ke GPU lain atau dilepas");
        var bounds = _output.Description.DesktopCoordinates;
        if (bounds.Right - bounds.Left != _desktopWidth || bounds.Bottom - bounds.Top != _desktopHeight)
        {
            return (false, $"resolusi monitor berubah ke {bounds.Right - bounds.Left}x{bounds.Bottom - bounds.Top}");
        }
        try
        {
            _duplication = Duplicate(_output);
        }
        catch (SharpGenException e)
        {
            var code = e.ResultCode.Code;
            if (code == DxgiResult.Unsupported.Code) return (false, "Desktop Duplication tidak didukung GPU ini (laptop dengan dua GPU? jalankan TabMon di GPU yang memegang layar)");
            if (IsDeviceLost(e.ResultCode)) return (false, "GPU direset atau dilepas");
            var waitingFor = code == Result.AccessDenied.Code ? "layar terkunci atau dialog UAC terbuka"
                : code == DxgiResult.NotCurrentlyAvailable.Code ? "terlalu banyak aplikasi merekam layar"
                : code == DxgiResult.SessionDisconnected.Code ? "sesi Remote Desktop terputus"
                : e.ResultCode.Description.Trim();
            if (waitingFor != _waitingFor)
            {
                _waitingFor = waitingFor;
                Log.Warn($"Rekam layar menunggu: {waitingFor}.");
            }
            _output.Dispose();
            _output = null; // the monitor may have changed: look it up again
            return (false, null);
        }
        if (_waitingFor is not null)
        {
            _waitingFor = null;
            Log.Info("Rekam layar jalan lagi.");
        }
        _rotation = _duplication.Description.Rotation switch
        {
            ModeRotation.Rotate90 => SourceRotation.Rotate90,
            ModeRotation.Rotate180 => SourceRotation.Rotate180,
            ModeRotation.Rotate270 => SourceRotation.Rotate270,
            _ => SourceRotation.Identity,
        };
        _needImage = true;
        return (true, null);
    }

    private IDXGIOutputDuplication Duplicate(IDXGIOutput1 output)
    {
        using var output5 = output.QueryInterfaceOrNull<IDXGIOutput5>();
        if (output5 is not null)
        {
            try
            {
                return output5.DuplicateOutput1(_d3d.Device, DuplicationFormats);
            }
            catch (SharpGenException e) when (e.ResultCode.Code == Result.InvalidArg.Code || e.ResultCode.Code == DxgiResult.Unsupported.Code)
            {
                // Older drivers, or a process that is not per-monitor DPI aware: the original call still works.
            }
        }
        return output.DuplicateOutput(_d3d.Device);
    }

    /// <summary>Follows the input desktop, so duplication works again once the lock screen or UAC is gone.</summary>
    private void AttachToInputDesktop()
    {
        var desktop = Native.OpenInputDesktop(0, false, Native.GenericAll);
        if (desktop == 0) return;
        if (!Native.SetThreadDesktop(desktop))
        {
            Native.CloseDesktop(desktop);
            return;
        }
        if (_threadDesktop != 0) Native.CloseDesktop(_threadDesktop);
        _threadDesktop = desktop;
    }

    private unsafe (bool Changed, string? Stop) TakeFrame(OutduplFrameInfo info, IDXGIResource? resource)
    {
        var changed = false;
        if (resource is not null && (info.LastPresentTime != 0 || _needImage))
        {
            using var texture = resource.QueryInterface<ID3D11Texture2D>();
            var stop = EnsureResources(texture.Description);
            if (stop is not null) return (false, stop);
            _d3d.Context.CopyResource(_desktop, texture);
            _needImage = false;
            changed = true;
        }
        if (info.LastMouseUpdateTime != 0)
        {
            var visible = (bool)info.PointerPosition.Visible;
            var position = info.PointerPosition.Position;
            if (visible != _pointerVisible || (visible && (position.X != _pointerX || position.Y != _pointerY))) changed = true;
            _pointerVisible = visible;
            _pointerX = position.X;
            _pointerY = position.Y;
        }
        if (info.PointerShapeBufferSize > 0)
        {
            if (_pointerBuffer.Length < info.PointerShapeBufferSize) _pointerBuffer = new byte[info.PointerShapeBufferSize];
            fixed (byte* buffer = _pointerBuffer)
            {
                var result = _duplication!.GetFramePointerShape((uint)_pointerBuffer.Length, (nint)buffer, out var required, out var shape);
                if (result.Success)
                {
                    _pointerShape = PointerShape.FromDxgi((int)shape.Type, (int)shape.Width, (int)shape.Height, (int)shape.Pitch, _pointerBuffer.AsSpan(0, (int)required).ToArray());
                    changed |= _pointerVisible;
                }
            }
        }
        return (changed, null);
    }

    /// <summary>Textures and the converter for this image size; a reason to stop when the monitor changed under us.</summary>
    private string? EnsureResources(Texture2DDescription image)
    {
        var width = (int)image.Width;
        var height = (int)image.Height;
        if (_desktop is not null && width == _imageWidth && height == _imageHeight) return null;
        // Duplication hands out the panel's orientation; accept an already turned image too.
        if ((width, height) != Orientation.Swap(_rotation, _desktopWidth, _desktopHeight))
        {
            if ((width, height) != (_desktopWidth, _desktopHeight)) return $"resolusi monitor berubah ke {width}x{height}";
            _rotation = SourceRotation.Identity;
        }
        DisposeResources();
        _imageWidth = width;
        _imageHeight = height;
        _desktop = _d3d.CreateTexture(width, height, image.Format, BindFlags.RenderTarget | BindFlags.ShaderResource);
        _converter = VideoProcessorConverter.TryCreate(_d3d, width, height, image.Format, _rotation, _width, _height, _content, _fps, out var reason);
        if (_converter is not null)
        {
            _cpuPath = false;
            _composed = _d3d.CreateTexture(width, height, image.Format, BindFlags.RenderTarget | BindFlags.ShaderResource);
            _pool = new Nv12TexturePool(_d3d, _width, _height, PoolCapacity);
            Log.Info($"Rekam layar: {MonitorName} {_desktopWidth}x{_desktopHeight}{RotationNote()} → {_width}x{_height} (GPU video processor, {_d3d.AdapterName}).");
        }
        else
        {
            _cpuPath = true;
            _cpuStaging = _d3d.CreateTexture(width, height, image.Format, BindFlags.None, ResourceUsage.Staging, CpuAccessFlags.Read | CpuAccessFlags.Write);
            Log.Warn($"Rekam layar: konversi warna di CPU ({reason}); lebih berat untuk prosesor.");
        }
        return null;
    }

    private string RotationNote() => _rotation == SourceRotation.Identity ? "" : $" (diputar {_rotation})";

    private bool Emit() => _cpuPath ? EmitOnCpu() : EmitOnGpu();

    private bool EmitOnGpu()
    {
        var texture = _pool!.Rent();
        if (texture is null) return false;
        try
        {
            var source = _desktop!;
            if (CursorBounds() is { } bounds)
            {
                _d3d.Context.CopyResource(_composed, _desktop);
                DrawCursorOnGpu(_composed!, bounds);
                source = _composed!;
            }
            _converter!.Convert(source, texture);
        }
        catch
        {
            _pool.Return(texture);
            throw;
        }
        Deliver(new D3D11Nv12Frame(_pool, texture));
        return true;
    }

    private unsafe bool EmitOnCpu()
    {
        // Like the GPU pool: a stalled session must not make capture allocate without end.
        if (Volatile.Read(ref _cpuFramesInFlight) >= PoolCapacity) return false;
        var size = _width * _height * 3 / 2;
        if (!_cpuBuffers.TryTake(out var buffer) || buffer.Length != size) buffer = new byte[size];
        var context = _d3d.Context;
        var staging = _cpuStaging!;
        context.CopyResource(staging, _desktop);
        var mapped = context.Map(staging, 0, MapMode.ReadWrite);
        try
        {
            var stride = (int)mapped.RowPitch;
            var length = stride * (_imageHeight - 1) + _imageWidth * 4;
            if (CursorBounds() is not null)
            {
                var image = new Span<byte>((void*)mapped.DataPointer, length);
                PointerBlender.Blend(_pointerShape!, _pointerX, _pointerY, _rotation, _desktopWidth, _desktopHeight, image, stride, new PixelRect(0, 0, _imageWidth, _imageHeight));
            }
            ConvertOnCpu(mapped.DataPointer, length, stride, buffer);
        }
        finally
        {
            context.Unmap(staging, 0);
        }
        Interlocked.Increment(ref _cpuFramesInFlight);
        Deliver(new Nv12Frame(_width, _height, buffer, ReturnCpuBuffer));
        return true;
    }

    private unsafe void ConvertOnCpu(nint pixels, int length, int stride, byte[] nv12)
    {
        var bands = Math.Clamp(Environment.ProcessorCount, 1, 8);
        var perBand = (_height / 2 + bands - 1) / bands;
        var (imageWidth, imageHeight, rotation, width, height, content) = (_imageWidth, _imageHeight, _rotation, _width, _height, _content);
        Parallel.For(0, bands, band =>
        {
            var image = new ReadOnlySpan<byte>((void*)pixels, length);
            Nv12Converter.BgraToNv12(image, imageWidth, imageHeight, stride, rotation, nv12, width, height, content, band * perBand, perBand);
        });
    }

    private void ReturnCpuBuffer(byte[] buffer)
    {
        _cpuBuffers.Add(buffer);
        Interlocked.Decrement(ref _cpuFramesInFlight);
    }

    /// <summary>The cursor's desktop box while it is visible on this monitor.</summary>
    private PixelRect? CursorBounds()
    {
        if (!_pointerVisible || _pointerShape is not { } shape) return null;
        var bounds = PointerBlender.DesktopBounds(shape, _pointerX, _pointerY, _desktopWidth, _desktopHeight);
        return bounds.IsEmpty ? null : bounds;
    }

    /// <summary>Reads the pixels under the cursor back, draws it on the CPU, and writes them again (tiny, once per frame).</summary>
    private unsafe void DrawCursorOnGpu(ID3D11Texture2D target, PixelRect bounds)
    {
        var region = Orientation.DesktopToImage(_rotation, bounds, _desktopWidth, _desktopHeight);
        if (_cursorStaging is null || _cursorStagingWidth < region.Width || _cursorStagingHeight < region.Height)
        {
            _cursorStaging?.Dispose();
            _cursorStagingWidth = Math.Max(region.Width, 64);
            _cursorStagingHeight = Math.Max(region.Height, 64);
            _cursorStaging = _d3d.CreateTexture(_cursorStagingWidth, _cursorStagingHeight, target.Description.Format, BindFlags.None, ResourceUsage.Staging, CpuAccessFlags.Read | CpuAccessFlags.Write);
        }
        var context = _d3d.Context;
        context.CopySubresourceRegion(_cursorStaging, 0, 0, 0, 0, target, 0, new Box(region.X, region.Y, 0, region.Right, region.Bottom, 1));
        var mapped = context.Map(_cursorStaging, 0, MapMode.ReadWrite);
        try
        {
            var stride = (int)mapped.RowPitch;
            var pixels = new Span<byte>((void*)mapped.DataPointer, stride * (region.Height - 1) + region.Width * 4);
            PointerBlender.Blend(_pointerShape!, _pointerX, _pointerY, _rotation, _desktopWidth, _desktopHeight, pixels, stride, region);
        }
        finally
        {
            context.Unmap(_cursorStaging, 0);
        }
        context.CopySubresourceRegion(target, 0, (uint)region.X, (uint)region.Y, 0, _cursorStaging, 0, new Box(0, 0, 0, region.Width, region.Height, 1));
    }

    private void Deliver(VideoFrame frame)
    {
        var queue = _queue;
        var onFrame = _onFrame;
        if (!_running || queue is null || onFrame is null)
        {
            frame.Dispose();
            return;
        }
        queue.Post(() => onFrame(frame));
    }

    private bool IsDeviceLost(Result result) =>
        result.Code == DxgiResult.DeviceRemoved.Code || result.Code == DxgiResult.DeviceReset.Code || result.Code == DxgiResult.DeviceHung.Code || _d3d.IsLost;

    private void DisposeResources()
    {
        _converter?.Dispose();
        _converter = null;
        _pool?.Dispose();
        _pool = null;
        _desktop?.Dispose();
        _desktop = null;
        _composed?.Dispose();
        _composed = null;
        _cursorStaging?.Dispose();
        _cursorStaging = null;
        _cpuStaging?.Dispose();
        _cpuStaging = null;
    }
}
