using System.Diagnostics;
using System.Globalization;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// <c>tabmon-host --selftest-encode file.h264</c>: encodes synthetic NV12 frames through the exact
/// production encoder path and writes the Annex-B stream, so the encoder settings and the SPS
/// rewrite can be checked with any decoder (ffprobe) without capture or a tablet.
/// </summary>
public static class EncoderSelfTest
{
    public static int Run(IHostPlatform platform, string outputPath, int width = 1_280, int height = 800, int fps = 60, int frames = 180)
    {
        var gate = new Lock();
        using var stream = new MemoryStream();
        var keyframes = 0;
        var received = 0;
        var largest = 0;
        var latencies = new List<ulong>();
        using var done = new ManualResetEventSlim();
        (byte[] Sps, byte[] Pps)? parameterSets = null;

        IVideoEncoder encoder;
        try
        {
            encoder = platform.CreateEncoder(new EncoderSettings(width, height, fps, 2_500), frame =>
            {
                lock (gate)
                {
                    stream.Write(frame.Data);
                    if (frame.IsKeyframe) keyframes++;
                    latencies.Add(frame.EncodeLatencyUs);
                    largest = Math.Max(largest, frame.Data.Length);
                    if (++received == frames) done.Set();
                }
            });
            encoder.ParameterSetsChanged += (sps, pps) =>
            {
                lock (gate) parameterSets = (sps, pps);
            };
            encoder.Start();
        }
        catch (Exception e) when (e is InvalidOperationException or NotSupportedException or System.Runtime.InteropServices.COMException or System.ComponentModel.Win32Exception)
        {
            Log.Error($"Encoder gagal dibuat: {e.Message}");
            return 1;
        }
        Log.Info($"Selftest encoder: {encoder.Description}, {width}x{height} @ {fps} fps, {frames} frame");

        var renderer = new TestPattern.Renderer(width, height, count: 60);
        var interval = Stopwatch.Frequency / fps;
        var start = Stopwatch.GetTimestamp();
        for (var index = 0; index < frames; index++)
        {
            if (index == frames / 2) encoder.ForceKeyframe(); // exercise IDR on demand
            using (var frame = renderer.Frame(index % 60))
            {
                encoder.Encode(frame, (ulong)(index * 1_000_000L / fps));
            }
            var target = start + (index + 1) * interval;
            while (Stopwatch.GetTimestamp() < target) Thread.Sleep(1);
        }
        if (!done.Wait(TimeSpan.FromSeconds(5)))
        {
            lock (gate) Log.Warn($"Tidak semua frame keluar dari encoder ({received}/{frames})");
        }
        encoder.Dispose();

        lock (gate)
        {
            try
            {
                File.WriteAllBytes(outputPath, stream.ToArray());
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                Log.Error($"Gagal menulis {outputPath}: {e.Message}");
                return 1;
            }
            var sorted = latencies.Order().ToList();
            double Ms(ulong us) => us / 1_000.0;
            var average = sorted.Count == 0 ? 0 : sorted.Average(v => (double)v) / 1_000;
            var p95 = sorted.Count == 0 ? 0 : Ms(sorted[Math.Min(sorted.Count - 1, sorted.Count * 95 / 100)]);
            Log.Info(string.Create(CultureInfo.InvariantCulture,
                $"latensi min {(sorted.Count == 0 ? 0 : Ms(sorted[0])):0.00} ms, median {(sorted.Count == 0 ? 0 : Ms(sorted[sorted.Count / 2])):0.00} ms"));
            Log.Info(string.Create(CultureInfo.InvariantCulture,
                $"Selftest: {received} frame, {keyframes} keyframe, {stream.Length / 1_024.0:0.0} KB total, frame terbesar {largest / 1_024.0:0.0} KB, latensi encode rata-rata {average:0.00} ms (p95 {p95:0.00} ms)"));
            if (parameterSets is { } sets && H264SpsRewriter.Parse(sets.Sps) is { } info)
            {
                Log.Info($"SPS: profile {info.ProfileIdc} level {info.LevelIdc} {info.Width}x{info.Height} ref={info.MaxNumRefFrames} "
                    + $"reorder={info.Restriction?.MaxNumReorderFrames.ToString(CultureInfo.InvariantCulture) ?? "-"} "
                    + $"dpb={info.Restriction?.MaxDecFrameBuffering.ToString(CultureInfo.InvariantCulture) ?? "-"} hex={DevicePairing.Hex(sets.Sps)}");
            }
            Log.Info($"Ditulis ke {outputPath}");
            return received == frames ? 0 : 1;
        }
    }
}
