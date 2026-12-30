using TabMon.Host;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace TabMon.Windows;

/// <summary>
/// NV12 textures for frames on their way to the encoder, reused once the encoder is done. A bounded
/// pool is also the capture's back-pressure: when every texture is still in flight, capture waits.
/// </summary>
internal sealed class Nv12TexturePool : IDisposable
{
    private readonly Lock _gate = new();
    private readonly Lock _readbackGate = new();
    private readonly Lock _uploadGate = new();
    private readonly Stack<ID3D11Texture2D> _free = new();
    private readonly int _capacity;
    private BindFlags _bind = BindFlags.RenderTarget | BindFlags.ShaderResource;
    private int _created;
    private bool _disposed;
    private ID3D11Texture2D? _readbackStaging;
    private ID3D11Texture2D? _uploadStaging;

    public Nv12TexturePool(D3DContext d3d, int width, int height, int capacity)
    {
        D3D = d3d;
        Width = width;
        Height = height;
        _capacity = capacity;
    }

    public D3DContext D3D { get; }

    public int Width { get; }

    public int Height { get; }

    /// <summary>A free texture, or null when all are in flight (or the pool is gone).</summary>
    public ID3D11Texture2D? Rent()
    {
        lock (_gate)
        {
            if (_disposed) return null;
            if (_free.TryPop(out var texture)) return texture;
            if (_created >= _capacity) return null;
            _created++;
        }
        try
        {
            return Create();
        }
        catch
        {
            lock (_gate) _created--;
            throw;
        }
    }

    public void Return(ID3D11Texture2D texture)
    {
        lock (_gate)
        {
            if (!_disposed)
            {
                _free.Push(texture);
                return;
            }
        }
        texture.Dispose();
    }

    /// <summary>Copies a texture of this pool out as CPU NV12 (for encoders that work in memory).</summary>
    public unsafe bool Readback(ID3D11Texture2D texture, Span<byte> destination)
    {
        if (destination.Length < Width * Height * 3 / 2) return false;
        lock (_readbackGate)
        {
            lock (_gate)
            {
                if (_disposed) return false;
            }
            _readbackStaging ??= D3D.CreateTexture(Width, Height, Format.NV12, BindFlags.None, ResourceUsage.Staging, CpuAccessFlags.Read);
            var context = D3D.Context;
            context.CopyResource(_readbackStaging, texture);
            var mapped = context.Map(_readbackStaging, 0, MapMode.Read);
            try
            {
                // Planar NV12 maps as the Y plane, then CbCr at RowPitch × Height (the texture's height).
                var source = (byte*)mapped.DataPointer;
                var pitch = (long)mapped.RowPitch;
                for (var y = 0; y < Height; y++) new ReadOnlySpan<byte>(source + y * pitch, Width).CopyTo(destination.Slice(y * Width, Width));
                var chroma = source + pitch * Height;
                var chromaOut = destination[(Width * Height)..];
                for (var y = 0; y < Height / 2; y++) new ReadOnlySpan<byte>(chroma + y * pitch, Width).CopyTo(chromaOut.Slice(y * Width, Width));
            }
            finally
            {
                context.Unmap(_readbackStaging, 0);
            }
            return true;
        }
    }

    /// <summary>A texture of this pool holding CPU NV12 (for a hardware encoder fed from memory), or null when none is free.</summary>
    public unsafe ID3D11Texture2D? Upload(ReadOnlySpan<byte> nv12)
    {
        if (nv12.Length < Width * Height * 3 / 2) throw new ArgumentException("NV12 buffer too small");
        var texture = Rent();
        if (texture is null) return null;
        try
        {
            lock (_uploadGate)
            {
                _uploadStaging ??= D3D.CreateTexture(Width, Height, Format.NV12, BindFlags.None, ResourceUsage.Staging, CpuAccessFlags.Write);
                var context = D3D.Context;
                var mapped = context.Map(_uploadStaging, 0, MapMode.Write);
                try
                {
                    var target = (byte*)mapped.DataPointer;
                    var pitch = (long)mapped.RowPitch;
                    for (var y = 0; y < Height; y++) nv12.Slice(y * Width, Width).CopyTo(new Span<byte>(target + y * pitch, Width));
                    var chroma = target + pitch * Height;
                    var chromaIn = nv12[(Width * Height)..];
                    for (var y = 0; y < Height / 2; y++) chromaIn.Slice(y * Width, Width).CopyTo(new Span<byte>(chroma + y * pitch, Width));
                }
                finally
                {
                    context.Unmap(_uploadStaging, 0);
                }
                context.CopyResource(texture, _uploadStaging);
            }
            return texture;
        }
        catch
        {
            Return(texture);
            throw;
        }
    }

    /// <summary>Frees the idle textures now and the ones in flight when they come back.</summary>
    public void Dispose()
    {
        lock (_readbackGate)
        lock (_uploadGate)
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            while (_free.TryPop(out var texture)) texture.Dispose();
            _readbackStaging?.Dispose();
            _readbackStaging = null;
            _uploadStaging?.Dispose();
            _uploadStaging = null;
        }
    }

    private ID3D11Texture2D Create()
    {
        try
        {
            return D3D.CreateTexture(Width, Height, Format.NV12, _bind);
        }
        catch (SharpGen.Runtime.SharpGenException) when (_bind.HasFlag(BindFlags.ShaderResource))
        {
            // Some drivers cannot sample NV12; the video processor and encoders only need a render target.
            _bind = BindFlags.RenderTarget;
            return D3D.CreateTexture(Width, Height, Format.NV12, _bind);
        }
    }
}

/// <summary>A frame in a pooled NV12 texture; the texture goes back to the pool with the last reference.</summary>
internal sealed class D3D11Nv12Frame(Nv12TexturePool pool, ID3D11Texture2D texture) : VideoFrame(pool.Width, pool.Height)
{
    public Nv12TexturePool Pool { get; } = pool;

    public ID3D11Texture2D Texture { get; } = texture;

    public override bool TryCopyNv12(Span<byte> destination) => Pool.Readback(Texture, destination);

    protected override void Recycle() => Pool.Return(Texture);
}
