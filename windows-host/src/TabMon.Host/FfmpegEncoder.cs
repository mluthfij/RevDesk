using System.Buffers.Binary;
using System.Diagnostics;
using System.Globalization;
using System.Threading.Channels;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// Development encoder: libx264 in an ffmpeg child process, so the whole host runs (and is tested)
/// where Media Foundation is missing. Raw NV12 goes in on stdin; FLV comes out on stdout because FLV
/// gives every packet its size and keyframe flag and carries SPS/PPS as an avcC record. ffmpeg cannot
/// be asked for an IDR while it runs, so keyframes come every second (keyint = fps) instead.
/// </summary>
public sealed class FfmpegEncoder : VideoEncoderBase
{
    private readonly string _ffmpeg;
    private readonly Lock _gate = new();
    private readonly Queue<(ulong PtsUs, ulong SubmittedNs)> _pending = new();
    private readonly System.Collections.Concurrent.ConcurrentBag<byte[]> _readbackBuffers = [];
    private Channel<(Nv12Frame Frame, ulong PtsUs)>? _input;
    private Process? _process;
    private Thread? _writer;
    private int _generation;
    private volatile bool _restart;
    private bool _warnedFormat;

    public FfmpegEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame, string? ffmpegPath = null) : base(settings, onFrame)
    {
        _ffmpeg = ffmpegPath ?? Find() ?? throw new InvalidOperationException("ffmpeg tidak ditemukan: pasang ffmpeg (dengan libx264) atau set TABMON_FFMPEG.");
    }

    public override string Description => "ffmpeg libx264 (dev)";

    /// <summary>TABMON_FFMPEG, then PATH, then the usual Homebrew and system locations.</summary>
    public static string? Find()
    {
        if (Environment.GetEnvironmentVariable("TABMON_FFMPEG") is { Length: > 0 } explicitPath && File.Exists(explicitPath)) return explicitPath;
        var name = OperatingSystem.IsWindows() ? "ffmpeg.exe" : "ffmpeg";
        var path = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in path.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var candidate = Path.Combine(dir, name);
            if (File.Exists(candidate)) return candidate;
        }
        foreach (var candidate in new[] { "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg" })
        {
            if (File.Exists(candidate)) return candidate;
        }
        return null;
    }

    public override void Start()
    {
        lock (_gate)
        {
            if (_input is not null) return;
        }
        Launch();
        var input = Channel.CreateBounded<(Nv12Frame Frame, ulong PtsUs)>(new BoundedChannelOptions(2) { SingleReader = true });
        var writer = new Thread(() => WriteLoop(input)) { IsBackground = true, Name = "tabmon.ffmpeg.writer" };
        lock (_gate)
        {
            _input = input;
            _writer = writer;
        }
        writer.Start();
        Log.Info($"Encoder H.264 siap: {Width}x{Height} @ {Fps} fps, {BitrateKbps} kbps ({Description}, keyframe tiap detik)");
    }

    public override void Stop()
    {
        Channel<(Nv12Frame Frame, ulong PtsUs)>? input;
        Process? process;
        Thread? writer;
        lock (_gate)
        {
            input = _input;
            process = _process;
            writer = _writer;
            _input = null;
            _process = null;
            _writer = null;
            _generation++;
            _pending.Clear();
        }
        input?.Writer.TryComplete();
        Kill(process);
        writer?.Join(TimeSpan.FromSeconds(2));
        while (input?.Reader.TryRead(out var left) == true) left.Frame.Dispose();
    }

    public override void Encode(VideoFrame frame, ulong ptsUs)
    {
        // An IDR cannot be forced in a running ffmpeg; the next periodic keyframe is at most 1 s away.
        TakeForceKeyframe();
        Channel<(Nv12Frame Frame, ulong PtsUs)>? input;
        lock (_gate) input = _input;
        if (input is null) return;
        var nv12 = frame.Width == Width && frame.Height == Height ? InMemory(frame) : null;
        if (nv12 is null)
        {
            if (!_warnedFormat)
            {
                _warnedFormat = true;
                Log.Warn($"ffmpeg butuh NV12 {Width}x{Height}; frame {frame.GetType().Name} {frame.Width}x{frame.Height} dilewati.");
            }
            NoteSkipped(wasForcedKeyframe: false);
            return;
        }
        if (!input.Writer.TryWrite((nv12, ptsUs)))
        {
            // ffmpeg is behind: the frame never reaches the encoder, so no reference is lost.
            nv12.Dispose();
            NoteSkipped(wasForcedKeyframe: false);
        }
    }

    /// <summary>The frame as CPU NV12 with a reference for the writer: retained as is, or read back (GPU frames).</summary>
    private Nv12Frame? InMemory(VideoFrame frame)
    {
        if (frame is Nv12Frame nv12)
        {
            nv12.Retain();
            return nv12;
        }
        var size = Width * Height * 3 / 2;
        if (!_readbackBuffers.TryTake(out var buffer) || buffer.Length != size) buffer = new byte[size];
        if (frame.TryCopyNv12(buffer)) return new Nv12Frame(Width, Height, buffer, _readbackBuffers.Add);
        _readbackBuffers.Add(buffer);
        return null;
    }

    /// <summary>ffmpeg cannot change rate while running: the next frame starts a new one (with an IDR).</summary>
    protected override void ApplyRate() => _restart = true;

    private string[] Arguments()
    {
        var kbps = BitrateKbps;
        var burst = (kbps * 5 / 4).ToString(CultureInfo.InvariantCulture);
        return
        [
            "-hide_banner", "-loglevel", "error",
            "-probesize", "32", "-analyzeduration", "0",
            "-f", "rawvideo", "-pix_fmt", "nv12", "-video_size", $"{Width}x{Height}",
            "-framerate", Fps.ToString(CultureInfo.InvariantCulture), "-i", "pipe:0",
            "-an", "-fps_mode", "passthrough",
            "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-profile:v", "baseline",
            "-x264-params", $"keyint={Fps}:scenecut=0:ref=1:bframes=0",
            "-b:v", $"{kbps}k", "-maxrate", $"{burst}k", "-bufsize", $"{burst}k",
            "-colorspace", "bt470bg", "-color_primaries", "smpte170m", "-color_trc", "bt709", "-color_range", "tv",
            "-flush_packets", "1", "-f", "flv", "pipe:1",
        ];
    }

    private Process Launch()
    {
        var info = new ProcessStartInfo(_ffmpeg)
        {
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (var argument in Arguments()) info.ArgumentList.Add(argument);
        var process = Process.Start(info) ?? throw new InvalidOperationException("ffmpeg gagal dijalankan");
        process.ErrorDataReceived += (_, e) =>
        {
            if (!string.IsNullOrWhiteSpace(e.Data)) Log.Warn($"ffmpeg: {e.Data}");
        };
        process.BeginErrorReadLine();
        int generation;
        Process? previous;
        lock (_gate)
        {
            previous = _process;
            _process = process;
            generation = ++_generation;
            _pending.Clear();
        }
        Kill(previous);
        new Thread(() => ReadLoop(process, generation)) { IsBackground = true, Name = "tabmon.ffmpeg.reader" }.Start();
        return process;
    }

    private static void Kill(Process? process)
    {
        if (process is null) return;
        try
        {
            process.StandardInput.Close();
        }
        catch (Exception e) when (e is IOException or InvalidOperationException)
        {
        }
        try
        {
            if (!process.WaitForExit(500)) process.Kill(entireProcessTree: true);
        }
        catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception)
        {
        }
        process.Dispose();
    }

    private void WriteLoop(Channel<(Nv12Frame Frame, ulong PtsUs)> input)
    {
        var reader = input.Reader;
        while (reader.WaitToReadAsync().AsTask().GetAwaiter().GetResult())
        {
            while (reader.TryRead(out var item))
            {
                using var frame = item.Frame;
                Process? process;
                lock (_gate) process = ReferenceEquals(_input, input) ? _process : null;
                if (process is null) continue; // stopped
                if (_restart)
                {
                    _restart = false;
                    try
                    {
                        process = Launch();
                    }
                    catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception)
                    {
                        Log.Error($"ffmpeg gagal dijalankan ulang: {e.Message}");
                        NoteFailed();
                        _restart = true;
                        continue;
                    }
                    var stale = false;
                    lock (_gate)
                    {
                        // Stop ran while the new ffmpeg was starting: nobody else will end it.
                        if (!ReferenceEquals(_input, input))
                        {
                            if (ReferenceEquals(_process, process)) _process = null;
                            stale = true;
                        }
                    }
                    if (stale)
                    {
                        Kill(process);
                        continue;
                    }
                }
                lock (_gate) _pending.Enqueue((item.PtsUs, MonotonicClock.NowNs));
                try
                {
                    var stdin = process.StandardInput.BaseStream;
                    stdin.Write(frame.Data);
                    stdin.Flush();
                }
                catch (Exception e) when (e is IOException or ObjectDisposedException or InvalidOperationException)
                {
                    bool running;
                    lock (_gate) running = ReferenceEquals(_input, input);
                    if (!running) continue;
                    Log.Warn($"ffmpeg berhenti ({e.Message}); dijalankan ulang untuk frame berikutnya.");
                    _restart = true;
                    NoteFailed();
                }
            }
        }
    }

    private void ReadLoop(Process process, int generation)
    {
        try
        {
            var stream = process.StandardOutput.BaseStream;
            var header = new byte[13];
            stream.ReadExactly(header);
            if (header[0] != 'F' || header[1] != 'L' || header[2] != 'V')
            {
                Log.Warn("ffmpeg: keluaran bukan FLV.");
                return;
            }
            var skip = (int)BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(5)) - 9;
            if (skip > 0) stream.ReadExactly(new byte[skip]);
            var nalLengthSize = 4;
            var tag = new byte[11];
            while (true)
            {
                if (stream.ReadAtLeast(tag, tag.Length, throwOnEndOfStream: false) < tag.Length) return;
                var type = tag[0] & 0x1F;
                var size = (tag[1] << 16) | (tag[2] << 8) | tag[3];
                var data = new byte[size];
                stream.ReadExactly(data);
                stream.ReadExactly(tag.AsSpan(0, 4)); // PreviousTagSize
                if (type != 9 || size < 5 || (data[0] & 0x0F) != 7) continue;
                var isKeyframe = data[0] >> 4 == 1;
                switch (data[1])
                {
                    case 0:
                        if (ParseAvcC(data.AsSpan(5)) is { } config && IsCurrent(generation))
                        {
                            nalLengthSize = config.NalLengthSize;
                            SetParameterSets(config.Sps, config.Pps);
                        }
                        break;
                    case 1:
                        (ulong PtsUs, ulong SubmittedNs) timing;
                        lock (_gate)
                        {
                            if (generation != _generation) return;
                            if (!_pending.TryDequeue(out timing)) timing = (0, MonotonicClock.NowNs);
                        }
                        var nals = AnnexB.NalUnitsFromAvcc(data.AsSpan(5), nalLengthSize);
                        if (nals is null)
                        {
                            NoteFailed();
                            break;
                        }
                        Deliver(nals, isKeyframe, timing.PtsUs, timing.SubmittedNs);
                        break;
                }
            }
        }
        catch (Exception e) when (e is IOException or EndOfStreamException or ObjectDisposedException or InvalidOperationException)
        {
        }
    }

    private bool IsCurrent(int generation)
    {
        lock (_gate) return generation == _generation;
    }

    /// <summary>AVCDecoderConfigurationRecord: the first SPS and PPS, and the NAL length size.</summary>
    internal static (byte[] Sps, byte[] Pps, int NalLengthSize)? ParseAvcC(ReadOnlySpan<byte> record)
    {
        if (record.Length < 7 || record[0] != 1) return null;
        var nalLengthSize = (record[4] & 0x03) + 1;
        var offset = 5;
        byte[]? sps = null, pps = null;
        for (var set = 0; set < 2; set++)
        {
            if (offset >= record.Length) return null;
            var count = set == 0 ? record[offset] & 0x1F : record[offset];
            offset++;
            for (var i = 0; i < count; i++)
            {
                if (offset + 2 > record.Length) return null;
                var length = BinaryPrimitives.ReadUInt16BigEndian(record[offset..]);
                offset += 2;
                if (offset + length > record.Length) return null;
                var unit = record.Slice(offset, length).ToArray();
                offset += length;
                if (set == 0) sps ??= unit;
                else pps ??= unit;
            }
        }
        return sps is not null && pps is not null ? (sps, pps, nalLengthSize) : null;
    }
}
