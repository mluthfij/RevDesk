using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// How a captured image is turned relative to the desktop it shows (DXGI_MODE_ROTATION): Desktop
/// Duplication hands out the panel's own orientation, so a portrait monitor arrives on its side.
/// </summary>
public enum SourceRotation
{
    Identity,
    Rotate90,
    Rotate180,
    Rotate270,
}

/// <summary>An integer pixel rect: <see cref="X"/>, <see cref="Y"/> included, <see cref="Right"/>, <see cref="Bottom"/> not.</summary>
public readonly record struct PixelRect(int X, int Y, int Width, int Height)
{
    public int Right => X + Width;

    public int Bottom => Y + Height;

    public bool IsEmpty => Width <= 0 || Height <= 0;

    public static PixelRect From(RectD rect) => new((int)rect.X, (int)rect.Y, (int)rect.Width, (int)rect.Height);
}

/// <summary>Coordinates between the desktop (what the user sees) and a captured image in panel orientation.</summary>
public static class Orientation
{
    /// <summary>The size on the other side: a desktop's image size, or an image's desktop size (the same swap).</summary>
    public static (int Width, int Height) Swap(SourceRotation rotation, int width, int height) =>
        rotation is SourceRotation.Rotate90 or SourceRotation.Rotate270 ? (height, width) : (width, height);

    /// <summary>Where desktop pixel (x, y) sits in the image.</summary>
    public static (int X, int Y) DesktopToImage(SourceRotation rotation, int x, int y, int desktopWidth, int desktopHeight) => rotation switch
    {
        SourceRotation.Rotate90 => (y, desktopWidth - 1 - x),
        SourceRotation.Rotate180 => (desktopWidth - 1 - x, desktopHeight - 1 - y),
        SourceRotation.Rotate270 => (desktopHeight - 1 - y, x),
        _ => (x, y),
    };

    /// <summary>The image rect that holds a desktop rect.</summary>
    public static PixelRect DesktopToImage(SourceRotation rotation, PixelRect rect, int desktopWidth, int desktopHeight) => rotation switch
    {
        SourceRotation.Rotate90 => new PixelRect(rect.Y, desktopWidth - rect.Right, rect.Height, rect.Width),
        SourceRotation.Rotate180 => new PixelRect(desktopWidth - rect.Right, desktopHeight - rect.Bottom, rect.Width, rect.Height),
        SourceRotation.Rotate270 => new PixelRect(desktopHeight - rect.Bottom, rect.X, rect.Height, rect.Width),
        _ => rect,
    };
}

/// <summary>8-bit RGB to BT.601 limited-range YCbCr, the integer form video uses (no linearisation).</summary>
public static class Bt601
{
    public static byte Y(int r, int g, int b) => (byte)(((66 * r + 129 * g + 25 * b + 128) >> 8) + 16);

    public static byte Cb(int r, int g, int b) => (byte)(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);

    public static byte Cr(int r, int g, int b) => (byte)(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
}

/// <summary>
/// BGRA to NV12 on the CPU: the fallback for GPUs without a video processor, and the reference the
/// GPU conversion is checked against.
/// </summary>
public static class Nv12Converter
{
    private const byte BlackY = 16;
    private const byte NeutralChroma = 128;

    /// <summary>
    /// Scales a BGRA image (rows of <paramref name="imageStride"/> bytes, panel orientation) into NV12,
    /// BT.601 limited range, bilinear. <paramref name="content"/> (even-aligned, in video pixels) shows
    /// the whole image turned back to how the desktop looks; the rest of the frame is black.
    /// </summary>
    /// <param name="firstRowPair">With <paramref name="rowPairCount"/>: the output row pairs to write, so callers can split the work.</param>
    /// <param name="rowPairCount">How many row pairs; negative for all from <paramref name="firstRowPair"/> on.</param>
    public static void BgraToNv12(
        ReadOnlySpan<byte> bgra, int imageWidth, int imageHeight, int imageStride, SourceRotation rotation,
        Span<byte> nv12, int width, int height, PixelRect content, int firstRowPair = 0, int rowPairCount = -1)
    {
        if (width <= 0 || height <= 0 || width % 2 != 0 || height % 2 != 0) throw new ArgumentException("NV12 needs even, positive dimensions");
        if (nv12.Length < width * height * 3 / 2) throw new ArgumentException("NV12 buffer too small");
        if (imageWidth <= 0 || imageHeight <= 0 || imageStride < imageWidth * 4 || bgra.Length < (imageHeight - 1) * imageStride + imageWidth * 4)
        {
            throw new ArgumentException("BGRA image does not match its size");
        }
        var (desktopWidth, desktopHeight) = Orientation.Swap(rotation, imageWidth, imageHeight);
        var lastRowPair = rowPairCount < 0 ? height / 2 : Math.Min(height / 2, firstRowPair + rowPairCount);
        var luma = nv12[..(width * height)];
        var chroma = nv12.Slice(width * height, width * height / 2);
        // 16.16 fixed point: the desktop position each output pixel centre samples.
        var stepX = content.Width > 0 ? ((long)desktopWidth << 16) / content.Width : 0;
        var stepY = content.Height > 0 ? ((long)desktopHeight << 16) / content.Height : 0;
        var maxDesktopX = (long)(desktopWidth - 1) << 16;
        var maxDesktopY = (long)(desktopHeight - 1) << 16;
        for (var pair = firstRowPair; pair < lastRowPair; pair++)
        {
            var y0 = pair * 2;
            var row0 = luma.Slice(y0 * width, width);
            var row1 = luma.Slice((y0 + 1) * width, width);
            var chromaRow = chroma.Slice(pair * width, width);
            row0.Fill(BlackY);
            row1.Fill(BlackY);
            chromaRow.Fill(NeutralChroma);
            if (y0 < content.Y || y0 + 1 >= content.Bottom) continue;
            var desktopY0 = SamplePosition(y0 - content.Y, stepY);
            var desktopY1 = SamplePosition(y0 + 1 - content.Y, stepY);
            var left = Math.Max(0, content.X);
            var right = Math.Min(width, content.Right);
            for (var x = left; x + 1 < right; x += 2)
            {
                var desktopX0 = SamplePosition(x - content.X, stepX);
                var desktopX1 = SamplePosition(x + 1 - content.X, stepX);
                var (r00, g00, b00) = Sample(bgra, imageWidth, imageHeight, imageStride, rotation, maxDesktopX, maxDesktopY, desktopX0, desktopY0);
                var (r01, g01, b01) = Sample(bgra, imageWidth, imageHeight, imageStride, rotation, maxDesktopX, maxDesktopY, desktopX1, desktopY0);
                var (r10, g10, b10) = Sample(bgra, imageWidth, imageHeight, imageStride, rotation, maxDesktopX, maxDesktopY, desktopX0, desktopY1);
                var (r11, g11, b11) = Sample(bgra, imageWidth, imageHeight, imageStride, rotation, maxDesktopX, maxDesktopY, desktopX1, desktopY1);
                row0[x] = Bt601.Y(r00, g00, b00);
                row0[x + 1] = Bt601.Y(r01, g01, b01);
                row1[x] = Bt601.Y(r10, g10, b10);
                row1[x + 1] = Bt601.Y(r11, g11, b11);
                var r = (r00 + r01 + r10 + r11 + 2) >> 2;
                var g = (g00 + g01 + g10 + g11 + 2) >> 2;
                var b = (b00 + b01 + b10 + b11 + 2) >> 2;
                chromaRow[x] = Bt601.Cb(r, g, b);
                chromaRow[x + 1] = Bt601.Cr(r, g, b);
            }
        }
    }

    /// <summary>(i + 0.5) · step − 0.5 in 16.16: output pixel centre to source pixel coordinates.</summary>
    private static long SamplePosition(int index, long step) => index * step + step / 2 - 0x8000;

    private static (int R, int G, int B) Sample(
        ReadOnlySpan<byte> bgra, int imageWidth, int imageHeight, int stride, SourceRotation rotation,
        long maxDesktopX, long maxDesktopY, long desktopX, long desktopY)
    {
        desktopX = Math.Clamp(desktopX, 0, maxDesktopX);
        desktopY = Math.Clamp(desktopY, 0, maxDesktopY);
        var (fx, fy) = rotation switch
        {
            SourceRotation.Rotate90 => (desktopY, maxDesktopX - desktopX),
            SourceRotation.Rotate180 => (maxDesktopX - desktopX, maxDesktopY - desktopY),
            SourceRotation.Rotate270 => (maxDesktopY - desktopY, desktopX),
            _ => (desktopX, desktopY),
        };
        var x0 = (int)(fx >> 16);
        var y0 = (int)(fy >> 16);
        var ax = (int)((fx >> 8) & 0xFF);
        var ay = (int)((fy >> 8) & 0xFF);
        var x1 = Math.Min(x0 + 1, imageWidth - 1);
        var y1 = Math.Min(y0 + 1, imageHeight - 1);
        var p00 = y0 * stride + x0 * 4;
        var p01 = y0 * stride + x1 * 4;
        var p10 = y1 * stride + x0 * 4;
        var p11 = y1 * stride + x1 * 4;
        return (
            Lerp(bgra[p00 + 2], bgra[p01 + 2], bgra[p10 + 2], bgra[p11 + 2], ax, ay),
            Lerp(bgra[p00 + 1], bgra[p01 + 1], bgra[p10 + 1], bgra[p11 + 1], ax, ay),
            Lerp(bgra[p00], bgra[p01], bgra[p10], bgra[p11], ax, ay));
    }

    private static int Lerp(int c00, int c01, int c10, int c11, int ax, int ay)
    {
        var top = c00 * (256 - ax) + c01 * ax;
        var bottom = c10 * (256 - ax) + c11 * ax;
        return (top * (256 - ay) + bottom * ay + 32768) >> 16;
    }
}

/// <summary>DXGI_OUTDUPL_POINTER_SHAPE_TYPE.</summary>
public enum PointerShapeType
{
    /// <summary>1 bpp: an AND mask, then an XOR mask below it.</summary>
    Monochrome = 1,

    /// <summary>32 bpp BGRA with straight alpha.</summary>
    Color = 2,

    /// <summary>32 bpp BGR whose alpha byte says replace (0) or XOR (0xFF).</summary>
    MaskedColor = 4,
}

/// <summary>
/// A cursor image as Desktop Duplication reports it, in desktop orientation. <see cref="Height"/> is the
/// visible height: for monochrome shapes DXGI reports both masks, twice as tall.
/// </summary>
public sealed record PointerShape(PointerShapeType Type, int Width, int Height, int Pitch, byte[] Buffer)
{
    public static PointerShape FromDxgi(int type, int width, int reportedHeight, int pitch, byte[] buffer) =>
        new((PointerShapeType)type, width, type == (int)PointerShapeType.Monochrome ? reportedHeight / 2 : reportedHeight, pitch, buffer);
}

/// <summary>Draws the cursor into captured pixels (Desktop Duplication leaves it out of the image).</summary>
public static class PointerBlender
{
    /// <summary>The cursor's box on the desktop, clipped; empty when it is off this monitor.</summary>
    public static PixelRect DesktopBounds(PointerShape shape, int x, int y, int desktopWidth, int desktopHeight)
    {
        var left = Math.Max(0, x);
        var top = Math.Max(0, y);
        var right = Math.Min(desktopWidth, x + shape.Width);
        var bottom = Math.Min(desktopHeight, y + shape.Height);
        return right > left && bottom > top ? new PixelRect(left, top, right - left, bottom - top) : default;
    }

    /// <summary>
    /// Draws the cursor, its image's top-left at desktop (<paramref name="x"/>, <paramref name="y"/>), into
    /// <paramref name="bgra"/>: the part of the captured image (panel orientation) given by
    /// <paramref name="region"/>, rows of <paramref name="stride"/> bytes. Pixels outside the region are skipped.
    /// </summary>
    public static void Blend(
        PointerShape shape, int x, int y, SourceRotation rotation, int desktopWidth, int desktopHeight,
        Span<byte> bgra, int stride, PixelRect region)
    {
        var bounds = DesktopBounds(shape, x, y, desktopWidth, desktopHeight);
        var buffer = shape.Buffer;
        for (var desktopY = bounds.Y; desktopY < bounds.Bottom; desktopY++)
        {
            var sy = desktopY - y;
            for (var desktopX = bounds.X; desktopX < bounds.Right; desktopX++)
            {
                var sx = desktopX - x;
                var (imageX, imageY) = Orientation.DesktopToImage(rotation, desktopX, desktopY, desktopWidth, desktopHeight);
                var localX = imageX - region.X;
                var localY = imageY - region.Y;
                if ((uint)localX >= (uint)region.Width || (uint)localY >= (uint)region.Height) continue;
                var p = localY * stride + localX * 4;
                switch (shape.Type)
                {
                    case PointerShapeType.Monochrome:
                    {
                        var bit = 0x80 >> (sx & 7);
                        var and = (buffer[sy * shape.Pitch + (sx >> 3)] & bit) != 0;
                        var xor = (buffer[(sy + shape.Height) * shape.Pitch + (sx >> 3)] & bit) != 0;
                        for (var c = 0; c < 3; c++)
                        {
                            var value = and ? bgra[p + c] : 0;
                            bgra[p + c] = (byte)(xor ? value ^ 0xFF : value);
                        }
                        break;
                    }
                    case PointerShapeType.Color:
                    {
                        var s = sy * shape.Pitch + sx * 4;
                        var alpha = buffer[s + 3];
                        if (alpha == 0) break;
                        for (var c = 0; c < 3; c++) bgra[p + c] = (byte)((buffer[s + c] * alpha + bgra[p + c] * (255 - alpha) + 127) / 255);
                        break;
                    }
                    case PointerShapeType.MaskedColor:
                    {
                        var s = sy * shape.Pitch + sx * 4;
                        var xor = buffer[s + 3] != 0;
                        for (var c = 0; c < 3; c++) bgra[p + c] = xor ? (byte)(bgra[p + c] ^ buffer[s + c]) : buffer[s + c];
                        break;
                    }
                }
            }
        }
    }
}
