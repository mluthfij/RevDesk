using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace TabMon.Windows;

/// <summary>
/// The D3D11 device on the adapter that drives the primary monitor, shared by capture, colour
/// conversion and the hardware encoder so frames never leave the GPU. Multithread protected: the
/// capture thread, the encoder's threads and readbacks all use the one immediate context.
/// </summary>
internal sealed class D3DContext : IDisposable
{
    private static readonly FeatureLevel[] Levels = [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0, FeatureLevel.Level_10_1, FeatureLevel.Level_10_0];
    private readonly ID3D11Multithread _multithread;

    private D3DContext(IDXGIAdapter1 adapter, ID3D11Device device, ID3D11DeviceContext context, bool videoSupport)
    {
        Adapter = adapter;
        Device = device;
        Context = context;
        VideoSupport = videoSupport;
        _multithread = device.QueryInterface<ID3D11Multithread>();
        _multithread.SetMultithreadProtected(true);
        var description = adapter.Description1;
        AdapterName = description.Description.TrimEnd('\0');
        VendorId = description.VendorId;
        Luid = ((long)description.Luid.HighPart << 32) | description.Luid.LowPart;
        IsSoftware = (description.Flags & AdapterFlags.Software) != 0;
    }

    public IDXGIAdapter1 Adapter { get; }

    public ID3D11Device Device { get; }

    public ID3D11DeviceContext Context { get; }

    public string AdapterName { get; }

    public uint VendorId { get; }

    public long Luid { get; }

    /// <summary>WARP / Microsoft Basic Render Driver: no hardware encoder, slow video processor.</summary>
    public bool IsSoftware { get; }

    /// <summary>Created with D3D11_CREATE_DEVICE_VIDEO_SUPPORT (video processor and hardware encoders can use it).</summary>
    public bool VideoSupport { get; }

    /// <summary>True once the GPU was reset or removed (driver update, TDR): everything on it must be recreated.</summary>
    public bool IsLost => Device.DeviceRemovedReason.Failure;

    /// <summary>The device for the adapter that drives the primary monitor.</summary>
    public static D3DContext CreateForPrimaryMonitor()
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        for (uint index = 0; factory.EnumAdapters1(index, out var adapter).Success; index++)
        {
            var output = FindPrimaryOutput(adapter);
            if (output is null)
            {
                adapter.Dispose();
                continue;
            }
            output.Dispose();
            try
            {
                return Create(adapter);
            }
            catch
            {
                adapter.Dispose();
                throw;
            }
        }
        throw new InvalidOperationException("Tidak ada monitor utama yang terpasang ke desktop (layar mati, atau sesi Remote Desktop?).");
    }

    /// <summary>The primary monitor (top-left at 0,0 of the virtual desktop) if this adapter drives it.</summary>
    public static IDXGIOutput1? FindPrimaryOutput(IDXGIAdapter1 adapter)
    {
        for (uint index = 0; adapter.EnumOutputs(index, out var output).Success; index++)
        {
            var description = output.Description;
            var primary = description.AttachedToDesktop && description.DesktopCoordinates.Left == 0 && description.DesktopCoordinates.Top == 0;
            var output1 = primary ? output.QueryInterfaceOrNull<IDXGIOutput1>() : null;
            output.Dispose();
            if (output1 is not null) return output1;
        }
        return null;
    }

    /// <summary>Whether this device's adapter still drives the primary monitor (it moves when monitors are rearranged).</summary>
    public bool DrivesPrimaryMonitor()
    {
        using var output = FindPrimaryOutput(Adapter);
        return output is not null;
    }

    public ID3D11Texture2D CreateTexture(int width, int height, Format format, BindFlags bind, ResourceUsage usage = ResourceUsage.Default, CpuAccessFlags cpuAccess = CpuAccessFlags.None)
    {
        var description = new Texture2DDescription(format, (uint)width, (uint)height, 1, 1, bind, usage, cpuAccess, 1, 0, ResourceOptionFlags.None);
        return Device.CreateTexture2D(description);
    }

    /// <summary>Holds the device lock across calls that must not interleave with another thread's.</summary>
    public LockScope Lock()
    {
        _multithread.Enter();
        return new LockScope(_multithread);
    }

    public void Dispose()
    {
        _multithread.Dispose();
        Context.Dispose();
        Device.Dispose();
        Adapter.Dispose();
    }

    private static D3DContext Create(IDXGIAdapter1 adapter)
    {
        var result = D3D11.D3D11CreateDevice(adapter, DriverType.Unknown, DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport, Levels, out var device, out _, out var context);
        var videoSupport = result.Success;
        if (result.Failure)
        {
            result = D3D11.D3D11CreateDevice(adapter, DriverType.Unknown, DeviceCreationFlags.BgraSupport, Levels, out device, out _, out context);
        }
        if (result.Failure || device is null || context is null)
        {
            device?.Dispose();
            context?.Dispose();
            throw new InvalidOperationException($"Perangkat Direct3D 11 gagal dibuat ({result.Description.Trim()}).");
        }
        return new D3DContext(adapter, device, context, videoSupport);
    }

    public readonly struct LockScope(ID3D11Multithread multithread) : IDisposable
    {
        public void Dispose() => multithread.Leave();
    }
}
