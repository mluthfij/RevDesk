using System.Diagnostics;
using System.Globalization;
using TabMon.Core;
using TabMon.Host;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace TabMon.Windows;

/// <summary>Checks of the native layer that need a real Windows session (run on the CI runner and by hand).</summary>
public static class WindowsSelfTests
{
    /// <summary>
    /// Checks the GPU colour conversion against the CPU reference, then captures the primary monitor
    /// for a few seconds while moving the cursor, encodes it to <paramref name="outputPath"/> (Annex-B)
    /// and saves the first frame as <c>outputPath.nv12</c>. 0 when frames went all the way through.
    /// </summary>
    public static int Capture(string outputPath, int width, int height, int fps, double seconds = 5)
    {
        using var platform = new WindowsHostPlatform();
        Log.Info($"Platform: {platform.Name}");
        var d3d = platform.CurrentDevice();
        if (d3d is null)
        {
            Log.Error($"Layar tidak bisa direkam: {platform.CaptureProblem}");
            return 1;
        }
        Log.Info($"GPU: {d3d.AdapterName} (vendor 0x{d3d.VendorId:X4}{(d3d.IsSoftware ? ", software" : "")}{(d3d.VideoSupport ? ", video" : ", tanpa video support")})");
        var colourOk = CheckColour(d3d);

        IFrameSource source;
        try
        {
            source = platform.CreateScreenCapture(width, height, fps) ?? throw new InvalidOperationException("tidak ada sumber layar");
        }
        catch (InvalidOperationException e)
        {
            Log.Error($"Rekam layar gagal dibuat: {e.Message}");
            return 1;
        }
        using var sourceScope = source;
        Log.Info($"Sumber: {source.Description}; konten di video {source.Target?.ContentRect}");

        var gate = new Lock();
        var encoded = 0;
        var keyframes = 0;
        long bytes = 0;
        var latenciesMs = new List<double>();
        using var file = File.Create(outputPath);
        using var encoder = platform.CreateEncoder(new EncoderSettings(width, height, fps, 4_000), frame =>
        {
            lock (gate)
            {
                file.Write(frame.Data);
                encoded++;
                bytes += frame.Data.Length;
                if (frame.IsKeyframe) keyframes++;
                latenciesMs.Add(frame.EncodeLatencyUs / 1000.0);
            }
        });
        try
        {
            encoder.Start();
        }
        catch (InvalidOperationException e)
        {
            Log.Error($"Encoder gagal: {e.Message}");
            return 1;
        }
        Log.Info($"Encoder: {encoder.Description}");

        using var queue = new SerialQueue("tabmon.selftest.video", ThreadPriority.Highest);
        var captured = 0;
        string? firstFrame = null;
        var startNs = MonotonicClock.NowNs;
        ulong lastPts = 0;
        source.Start(queue, frame =>
        {
            using (frame)
            {
                captured++;
                if (firstFrame is null)
                {
                    var nv12 = new byte[width * height * 3 / 2];
                    var copied = frame.TryCopyNv12(nv12);
                    if (copied) File.WriteAllBytes(outputPath + ".nv12", nv12);
                    firstFrame = $"{frame.GetType().Name} {frame.Width}x{frame.Height}{(copied ? $", disimpan ke {outputPath}.nv12" : ", tidak bisa dibaca ke CPU")}";
                    Log.Info($"Frame pertama setelah {(MonotonicClock.NowNs - startNs) / 1_000_000} ms: {firstFrame}");
                    encoder.ForceKeyframe();
                }
                var pts = (MonotonicClock.NowNs - startNs) / 1_000;
                if (pts <= lastPts) pts = lastPts + 1;
                lastPts = pts;
                encoder.Encode(frame, pts);
            }
        });

        // Move the cursor in a circle: duplication only delivers changes, and an idle desktop has none.
        var bounds = source.Target?.DesktopBounds ?? new RectD(0, 0, 800, 600);
        Native.GetCursorPos(out var home);
        var centreX = bounds.X + bounds.Width / 2;
        var centreY = bounds.Y + bounds.Height / 2;
        var radius = Math.Min(bounds.Width, bounds.Height) / 4;
        var clock = Stopwatch.StartNew();
        var moved = 0;
        while (clock.Elapsed.TotalSeconds < seconds)
        {
            var angle = clock.Elapsed.TotalSeconds * Math.PI;
            if (Native.SetCursorPos((int)(centreX + radius * Math.Cos(angle)), (int)(centreY + radius * Math.Sin(angle)))) moved++;
            Thread.Sleep(16);
        }
        Native.SetCursorPos(home.X, home.Y);
        source.Stop();
        queue.Send(() => { });
        Thread.Sleep(500); // the encoder's last outputs
        var elapsed = clock.Elapsed.TotalSeconds;
        var usesCpu = source is DesktopDuplicationSource { UsesCpuConversion: true };
        encoder.Stop();

        double[] sorted;
        int encodedCount, keyframeCount;
        long byteCount;
        lock (gate)
        {
            sorted = [.. latenciesMs.Order()];
            encodedCount = encoded;
            keyframeCount = keyframes;
            byteCount = bytes;
        }
        Log.Info(string.Create(CultureInfo.InvariantCulture,
            $"Rekam layar {elapsed:F1} dtk: {captured} frame ({captured / elapsed:F1} fps; kursor digerakkan {moved}x), konversi {(usesCpu ? "CPU" : "GPU")}"));
        if (sorted.Length > 0)
        {
            Log.Info(string.Create(CultureInfo.InvariantCulture,
                $"Encode: {encodedCount} frame, {keyframeCount} keyframe, {byteCount / 1024.0:F1} KB; latensi rata-rata {sorted.Average():F2} ms, median {sorted[sorted.Length / 2]:F2} ms, p95 {sorted[(int)(sorted.Length * 0.95)]:F2} ms"));
        }
        var ok = captured > 0 && encodedCount > 0 && colourOk;
        Log.Info(ok ? $"Self-test rekam layar OK → {outputPath}" : "Self-test rekam layar GAGAL");
        return ok ? 0 : 1;
    }

    /// <summary>Publishes a test service through DNS-SD and waits for Windows to confirm it.</summary>
    public static int Bonjour(ushort port)
    {
        if (!DnsServiceAdvertiser.IsAvailable)
        {
            Log.Error("DnsServiceRegister tidak ada (Windows lebih lama dari 10 versi 1903?).");
            return 1;
        }
        using var advertiser = new DnsServiceAdvertiser();
        var txt = new Dictionary<string, string> { ["v"] = ProtocolConstants.Version.ToString(CultureInfo.InvariantCulture), ["w"] = "1280", ["h"] = "800", ["id"] = "selftest" };
        advertiser.Start($"TabMon Uji {Environment.MachineName}", ProtocolConstants.ServiceType, port, txt);
        var status = advertiser.WaitForRegistration(TimeSpan.FromSeconds(10));
        Log.Info(status is null ? "Bonjour: Windows tidak menjawab dalam 10 detik" : $"Bonjour: status pendaftaran {status} ({(status == 0 ? "terdaftar" : "gagal")})");
        Thread.Sleep(1000);
        advertiser.Stop();
        return status == 0 ? 0 : 1;
    }

    /// <summary>Verifies Win32 SendInput struct layout and cursor query without moving the pointer or pressing keys.</summary>
    public static int Input()
    {
        var expectedSize = IntPtr.Size == 8 ? 40 : 28;
        var actualSize = System.Runtime.InteropServices.Marshal.SizeOf<Native.Input>();
        var cursorOk = Native.GetCursorPos(out var pt);
        var vx = Native.GetSystemMetrics(Native.SmXVirtualScreen);
        var vy = Native.GetSystemMetrics(Native.SmYVirtualScreen);
        var vw = Native.GetSystemMetrics(Native.SmCxVirtualScreen);
        var vh = Native.GetSystemMetrics(Native.SmCyVirtualScreen);
        Log.Info($"Input struct sizeof(INPUT)={actualSize} (expected {expectedSize}), GetCursorPos={(cursorOk ? $"{pt.X},{pt.Y}" : "unavailable")}, virtual={vx},{vy} {vw}x{vh}");
        if (actualSize != expectedSize)
        {
            Log.Error("Ukuran struct INPUT tidak cocok dengan Win32 ABI.");
            return 1;
        }
        Log.Info("Self-test input ABI OK.");
        return 0;
    }

    /// <summary>Lists attached monitors and reports whether an IddCx virtual display driver is present.</summary>
    public static int ListDisplays()
    {
        var displays = D3DContext.ListDisplays();
        Log.Info($"Monitor terpasang: {displays.Count}, driver virtual display terdeteksi: {DisplayManager.HasVirtualDisplayAdapter()}");
        foreach (var d in displays)
        {
            Log.Info($"  {d.Description} at ({d.Left},{d.Top}) via {d.AdapterName}");
        }
        return displays.Count > 0 ? 0 : 1;
    }

    /// <summary>Lists audio render endpoints and briefly opens WASAPI loopback capture.</summary>
    public static int Audio()
    {
        var outputs = WindowsAudioDevices.ListOutputs();
        Log.Info($"Perangkat audio output: {outputs.Count}, virtual cable (mic): {WindowsAudioDevices.FindPreferredVirtualCableId() is not null}");
        foreach (var d in outputs)
        {
            Log.Info($"  {d.Name}{(d.IsVirtualCable ? " [virtual cable]" : "")}");
        }
        try
        {
            using var capture = new WasapiAudioCapture();
            var chunks = 0;
            capture.Start((_, bytes, rate, channels, isFloat) =>
            {
                if (Interlocked.Increment(ref chunks) == 1)
                {
                    Log.Info($"WASAPI loopback format: {rate} Hz, {channels} ch, {(isFloat ? "float32" : "int16")}, {bytes} B");
                }
            });
            Thread.Sleep(500);
            capture.Stop();
            Log.Info($"Self-test audio loopback OK ({chunks} buffer diterima).");
            return 0;
        }
        catch (Exception e)
        {
            Log.Warn($"WASAPI loopback tidak tersedia di mesin ini: {e.Message}");
            return 1;
        }
    }

    /// <summary>
    /// Colour bars through the GPU video processor, read back, compared with BT.601 limited range at
    /// each bar's centre: catches full-range or BT.709 output, which would tint every frame.
    /// </summary>
    private static unsafe bool CheckColour(D3DContext d3d)
    {
        const int width = 256, height = 64, barWidth = 32;
        (byte R, byte G, byte B)[] bars = [(255, 255, 255), (255, 255, 0), (0, 255, 255), (0, 255, 0), (255, 0, 255), (255, 0, 0), (0, 0, 255), (0, 0, 0)];
        var bgra = new byte[width * height * 4];
        for (var y = 0; y < height; y++)
        {
            for (var x = 0; x < width; x++)
            {
                var (r, g, b) = bars[x / barWidth];
                var p = (y * width + x) * 4;
                bgra[p] = b;
                bgra[p + 1] = g;
                bgra[p + 2] = r;
                bgra[p + 3] = 255;
            }
        }
        var description = new Texture2DDescription(Format.B8G8R8A8_UNorm, width, height, 1, 1, BindFlags.RenderTarget | BindFlags.ShaderResource, ResourceUsage.Default, CpuAccessFlags.None, 1, 0, ResourceOptionFlags.None);
        ID3D11Texture2D input;
        fixed (byte* pixels = bgra) input = d3d.Device.CreateTexture2D(description, new SubresourceData(pixels, width * 4, 0));
        using var inputScope = input;
        using var converter = VideoProcessorConverter.TryCreate(d3d, width, height, Format.B8G8R8A8_UNorm, SourceRotation.Identity, width, height, new PixelRect(0, 0, width, height), 30, out var reason);
        if (converter is null)
        {
            Log.Warn($"Cek warna GPU dilewati: {reason} (rekam layar akan memakai CPU).");
            return true;
        }
        using var pool = new Nv12TexturePool(d3d, width, height, 1);
        var output = pool.Rent() ?? throw new InvalidOperationException("tekstur NV12 gagal dibuat");
        var nv12 = new byte[width * height * 3 / 2];
        try
        {
            converter.Convert(input, output);
            if (!pool.Readback(output, nv12)) throw new InvalidOperationException("readback NV12 gagal");
        }
        finally
        {
            pool.Return(output);
        }
        var worstLuma = 0;
        var worstChroma = 0;
        var rows = new List<string>();
        for (var i = 0; i < bars.Length; i++)
        {
            var (r, g, b) = bars[i];
            var x = i * barWidth + barWidth / 2;
            var y = height / 2;
            var gotY = nv12[y * width + x];
            var gotCb = nv12[width * height + y / 2 * width + (x & ~1)];
            var gotCr = nv12[width * height + y / 2 * width + (x & ~1) + 1];
            worstLuma = Math.Max(worstLuma, Math.Abs(gotY - Bt601.Y(r, g, b)));
            worstChroma = Math.Max(worstChroma, Math.Max(Math.Abs(gotCb - Bt601.Cb(r, g, b)), Math.Abs(gotCr - Bt601.Cr(r, g, b))));
            rows.Add($"{gotY}/{gotCb}/{gotCr} (harus {Bt601.Y(r, g, b)}/{Bt601.Cb(r, g, b)}/{Bt601.Cr(r, g, b)})");
        }
        var ok = worstLuma <= 4 && worstChroma <= 4;
        Log.Info($"Cek warna GPU BT.601 limited: selisih maks Y {worstLuma}, CbCr {worstChroma} → {(ok ? "OK" : "SALAH")}");
        if (!ok || Log.Verbose) Log.Info($"Bar putih, kuning, cyan, hijau, magenta, merah, biru, hitam (Y/Cb/Cr): {string.Join("; ", rows)}");
        return ok;
    }
}
