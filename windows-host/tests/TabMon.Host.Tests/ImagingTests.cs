using TabMon.Host;

namespace TabMon.Host.Tests;

public sealed class ImagingTests
{
    [Theory]
    [InlineData(255, 255, 255, 235, 128, 128)]
    [InlineData(0, 0, 0, 16, 128, 128)]
    [InlineData(255, 0, 0, 82, 90, 240)]
    [InlineData(0, 255, 0, 144, 54, 34)]
    [InlineData(0, 0, 255, 41, 240, 110)]
    public void Bt601LimitedRangeMatchesTheStandardBars(int r, int g, int b, int y, int cb, int cr)
    {
        Assert.Equal(y, Bt601.Y(r, g, b));
        Assert.Equal(cb, Bt601.Cb(r, g, b));
        Assert.Equal(cr, Bt601.Cr(r, g, b));
    }

    [Fact]
    public void ConverterLetterboxesASolidImage()
    {
        var image = Solid(64, 32, r: 255, g: 0, b: 0);
        var nv12 = new byte[64 * 64 * 3 / 2];
        var content = PixelRect.From(DisplayTarget.Letterbox(64, 32, 64, 64));
        Assert.Equal(new PixelRect(0, 16, 64, 32), content);

        Nv12Converter.BgraToNv12(image, 64, 32, 64 * 4, SourceRotation.Identity, nv12, 64, 64, content);

        for (var y = 0; y < 64; y++)
        {
            var expected = y is >= 16 and < 48 ? 82 : 16;
            for (var x = 0; x < 64; x++) Assert.Equal(expected, nv12[y * 64 + x]);
        }
        for (var row = 0; row < 32; row++)
        {
            var inside = row is >= 8 and < 24;
            for (var x = 0; x < 64; x += 2)
            {
                Assert.Equal(inside ? 90 : 128, nv12[64 * 64 + row * 64 + x]);
                Assert.Equal(inside ? 240 : 128, nv12[64 * 64 + row * 64 + x + 1]);
            }
        }
    }

    [Theory]
    [InlineData(SourceRotation.Rotate90)]
    [InlineData(SourceRotation.Rotate180)]
    [InlineData(SourceRotation.Rotate270)]
    public void RotatedImagesConvertToTheSameFrame(SourceRotation rotation)
    {
        const int desktopWidth = 48, desktopHeight = 32;
        var desktop = Noise(desktopWidth, desktopHeight, seed: 7);
        var (imageWidth, imageHeight) = Orientation.Swap(rotation, desktopWidth, desktopHeight);
        var image = Turn(desktop, desktopWidth, desktopHeight, rotation);

        // 1:1 samples exact pixel centres, so the frames match exactly.
        var content = new PixelRect(0, 0, desktopWidth, desktopHeight);
        var expected = new byte[desktopWidth * desktopHeight * 3 / 2];
        var actual = new byte[expected.Length];
        Nv12Converter.BgraToNv12(desktop, desktopWidth, desktopHeight, desktopWidth * 4, SourceRotation.Identity, expected, desktopWidth, desktopHeight, content);
        Nv12Converter.BgraToNv12(image, imageWidth, imageHeight, imageWidth * 4, rotation, actual, desktopWidth, desktopHeight, content);
        Assert.Equal(expected, actual);

        // Scaled, the mirrored interpolation weights may round one step apart.
        var scaled = PixelRect.From(DisplayTarget.Letterbox(desktopWidth, desktopHeight, 40, 40));
        expected = new byte[40 * 40 * 3 / 2];
        actual = new byte[expected.Length];
        Nv12Converter.BgraToNv12(desktop, desktopWidth, desktopHeight, desktopWidth * 4, SourceRotation.Identity, expected, 40, 40, scaled);
        Nv12Converter.BgraToNv12(image, imageWidth, imageHeight, imageWidth * 4, rotation, actual, 40, 40, scaled);
        for (var i = 0; i < expected.Length; i++) Assert.InRange(actual[i] - expected[i], -2, 2);
    }

    [Fact]
    public void ConverterSplitsIntoRowPairs()
    {
        var image = Noise(40, 30, seed: 3);
        var content = PixelRect.From(DisplayTarget.Letterbox(40, 30, 32, 32));
        var whole = new byte[32 * 32 * 3 / 2];
        var parts = new byte[whole.Length];
        Nv12Converter.BgraToNv12(image, 40, 30, 40 * 4, SourceRotation.Identity, whole, 32, 32, content);
        Nv12Converter.BgraToNv12(image, 40, 30, 40 * 4, SourceRotation.Identity, parts, 32, 32, content, 0, 5);
        Nv12Converter.BgraToNv12(image, 40, 30, 40 * 4, SourceRotation.Identity, parts, 32, 32, content, 5);
        Assert.Equal(whole, parts);
    }

    [Fact]
    public void ColorCursorBlendsWithStraightAlpha()
    {
        var shape = new PointerShape(PointerShapeType.Color, 2, 1, 8, [0, 0, 255, 255, 0, 0, 255, 128]);
        var pixels = new byte[4 * 4 * 4];
        PointerBlender.Blend(shape, 1, 2, SourceRotation.Identity, 4, 4, pixels, 16, new PixelRect(0, 0, 4, 4));

        Assert.Equal([0, 0, 255], Pixel(pixels, 16, 1, 2));
        Assert.Equal([0, 0, 128], Pixel(pixels, 16, 2, 2));
        Assert.Equal([0, 0, 0], Pixel(pixels, 16, 3, 2));
    }

    [Fact]
    public void MonochromeCursorAppliesAndThenXor()
    {
        // One row, four pixels: AND 1,1,0,0 then XOR 1,0,1,0 (MSB first).
        var shape = PointerShape.FromDxgi(1, 4, 2, 1, [0b1100_0000, 0b1010_0000]);
        Assert.Equal(1, shape.Height);
        var pixels = new byte[4 * 4];
        for (var x = 0; x < 4; x++) pixels.AsSpan(x * 4, 3).Fill(100);

        PointerBlender.Blend(shape, 0, 0, SourceRotation.Identity, 4, 1, pixels, 16, new PixelRect(0, 0, 4, 1));

        Assert.Equal([155, 155, 155], Pixel(pixels, 16, 0, 0)); // invert
        Assert.Equal([100, 100, 100], Pixel(pixels, 16, 1, 0)); // transparent
        Assert.Equal([255, 255, 255], Pixel(pixels, 16, 2, 0)); // white
        Assert.Equal([0, 0, 0], Pixel(pixels, 16, 3, 0)); // black
    }

    [Fact]
    public void MaskedColorCursorReplacesOrXors()
    {
        var shape = new PointerShape(PointerShapeType.MaskedColor, 2, 1, 8, [10, 20, 30, 0, 0xFF, 0x0F, 0, 0xFF]);
        var pixels = new byte[2 * 4];
        pixels.AsSpan().Fill(0x55);

        PointerBlender.Blend(shape, 0, 0, SourceRotation.Identity, 2, 1, pixels, 8, new PixelRect(0, 0, 2, 1));

        Assert.Equal([10, 20, 30], Pixel(pixels, 8, 0, 0));
        Assert.Equal([0xAA, 0x5A, 0x55], Pixel(pixels, 8, 1, 0));
    }

    [Fact]
    public void CursorIsClippedToTheMonitor()
    {
        var shape = new PointerShape(PointerShapeType.Color, 2, 2, 8, Enumerable.Repeat((byte)255, 16).ToArray());
        Assert.Equal(new PixelRect(0, 0, 1, 1), PointerBlender.DesktopBounds(shape, -1, -1, 4, 4));
        Assert.True(PointerBlender.DesktopBounds(shape, 4, 0, 4, 4).IsEmpty);

        var pixels = new byte[4 * 4 * 4];
        PointerBlender.Blend(shape, -1, -1, SourceRotation.Identity, 4, 4, pixels, 16, new PixelRect(0, 0, 4, 4));
        Assert.Equal(3, pixels.Count(v => v == 255)); // only (0,0)'s B, G and R
    }

    [Theory]
    [InlineData(SourceRotation.Rotate90)]
    [InlineData(SourceRotation.Rotate180)]
    [InlineData(SourceRotation.Rotate270)]
    public void CursorLandsWhereTheRotatedDesktopPixelIs(SourceRotation rotation)
    {
        const int desktopWidth = 12, desktopHeight = 8;
        var shapeBytes = Noise(3, 2, seed: 11);
        for (var i = 3; i < shapeBytes.Length; i += 4) shapeBytes[i] = 255;
        var shape = new PointerShape(PointerShapeType.Color, 3, 2, 12, shapeBytes);

        var desktop = Noise(desktopWidth, desktopHeight, seed: 5);
        PointerBlender.Blend(shape, 7, 5, SourceRotation.Identity, desktopWidth, desktopHeight, desktop, desktopWidth * 4, new PixelRect(0, 0, desktopWidth, desktopHeight));
        var expected = Turn(desktop, desktopWidth, desktopHeight, rotation);

        var (imageWidth, imageHeight) = Orientation.Swap(rotation, desktopWidth, desktopHeight);
        var image = Turn(Noise(desktopWidth, desktopHeight, seed: 5), desktopWidth, desktopHeight, rotation);
        // Only the cursor's own region of the image, as the capture reads it back.
        var region = Orientation.DesktopToImage(rotation, PointerBlender.DesktopBounds(shape, 7, 5, desktopWidth, desktopHeight), desktopWidth, desktopHeight);
        var part = new byte[region.Width * region.Height * 4];
        for (var y = 0; y < region.Height; y++) image.AsSpan((region.Y + y) * imageWidth * 4 + region.X * 4, region.Width * 4).CopyTo(part.AsSpan(y * region.Width * 4));
        PointerBlender.Blend(shape, 7, 5, rotation, desktopWidth, desktopHeight, part, region.Width * 4, region);
        for (var y = 0; y < region.Height; y++) part.AsSpan(y * region.Width * 4, region.Width * 4).CopyTo(image.AsSpan((region.Y + y) * imageWidth * 4 + region.X * 4));

        Assert.Equal(imageWidth * imageHeight * 4, image.Length);
        Assert.Equal(expected, image);
    }

    private static byte[] Solid(int width, int height, byte r, byte g, byte b)
    {
        var pixels = new byte[width * height * 4];
        for (var i = 0; i < pixels.Length; i += 4)
        {
            pixels[i] = b;
            pixels[i + 1] = g;
            pixels[i + 2] = r;
            pixels[i + 3] = 255;
        }
        return pixels;
    }

    private static byte[] Noise(int width, int height, int seed)
    {
        var pixels = new byte[width * height * 4];
        new Random(seed).NextBytes(pixels);
        return pixels;
    }

    /// <summary>The panel-orientation image of a desktop picture.</summary>
    private static byte[] Turn(byte[] desktop, int desktopWidth, int desktopHeight, SourceRotation rotation)
    {
        var (imageWidth, _) = Orientation.Swap(rotation, desktopWidth, desktopHeight);
        var image = new byte[desktop.Length];
        for (var y = 0; y < desktopHeight; y++)
        {
            for (var x = 0; x < desktopWidth; x++)
            {
                var (ix, iy) = Orientation.DesktopToImage(rotation, x, y, desktopWidth, desktopHeight);
                desktop.AsSpan((y * desktopWidth + x) * 4, 4).CopyTo(image.AsSpan((iy * imageWidth + ix) * 4));
            }
        }
        return image;
    }

    private static byte[] Pixel(byte[] pixels, int stride, int x, int y) => pixels.AsSpan(y * stride + x * 4, 3).ToArray();
}
