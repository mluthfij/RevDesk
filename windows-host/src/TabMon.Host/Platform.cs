using System.Net;
using System.Net.Sockets;
using TabMon.Core;

namespace TabMon.Host;

/// <summary>
/// One uncompressed frame. Reference counted: a frame handed over carries one reference for the
/// receiver; whoever keeps it beyond that calls <see cref="Retain"/>, and every holder calls
/// <see cref="Dispose"/> when done (a capture pool then gets its texture back).
/// </summary>
public abstract class VideoFrame : IDisposable
{
    private int _references = 1;

    protected VideoFrame(int width, int height)
    {
        Width = width;
        Height = height;
    }

    public int Width { get; }

    public int Height { get; }

    /// <summary>
    /// Copies the picture out as CPU NV12 (Y rows of <see cref="Width"/> bytes, then interleaved CbCr at
    /// half height) for encoders that work in memory; a GPU frame reads its texture back. False when
    /// this frame cannot.
    /// </summary>
    public virtual bool TryCopyNv12(Span<byte> destination) => false;

    public VideoFrame Retain()
    {
        if (Interlocked.Increment(ref _references) <= 1) throw new ObjectDisposedException(GetType().Name);
        return this;
    }

    public void Dispose()
    {
        if (Interlocked.Decrement(ref _references) == 0) Recycle();
        GC.SuppressFinalize(this);
    }

    /// <summary>Called once the last reference is gone.</summary>
    protected virtual void Recycle()
    {
    }
}

/// <summary>CPU NV12, BT.601 limited range: the Y plane (stride = width), then interleaved CbCr at half height.</summary>
public sealed class Nv12Frame : VideoFrame
{
    private readonly Action<byte[]>? _recycle;

    /// <param name="recycle">Gets the buffer back once the last holder disposed the frame (a pool).</param>
    public Nv12Frame(int width, int height, byte[] data, Action<byte[]>? recycle = null) : base(width, height)
    {
        if (width <= 0 || height <= 0 || width % 2 != 0 || height % 2 != 0) throw new ArgumentException("NV12 needs even, positive dimensions");
        if (data.Length != width * height * 3 / 2) throw new ArgumentException($"NV12 {width}x{height} needs {width * height * 3 / 2} bytes, got {data.Length}");
        Data = data;
        _recycle = recycle;
    }

    public byte[] Data { get; }

    public override bool TryCopyNv12(Span<byte> destination)
    {
        if (destination.Length < Data.Length) return false;
        Data.CopyTo(destination);
        return true;
    }

    protected override void Recycle() => _recycle?.Invoke(Data);
}

/// <summary>One encoded access unit, Annex-B. Keyframes carry SPS + PPS inline.</summary>
public sealed record EncodedFrame(byte[] Data, bool IsKeyframe, ulong PtsUs, ulong EncodeLatencyUs);

public record struct EncoderStats(int Frames, int Keyframes, long Bytes, int Dropped, ulong EncodeLatencyUsTotal);

public sealed record EncoderSettings(int Width, int Height, int Fps, int BitrateKbps);

/// <summary>
/// H.264 tuned for latency over everything else: Constrained Baseline, no reordering, one reference
/// frame, no frame delay, bounded bursts, IDR on demand, a 10 s keyframe safety net, BT.601 limited.
/// </summary>
public interface IVideoEncoder : IDisposable
{
    /// <summary>For the log: which encoder this is (hardware MFT name, ffmpeg, …).</summary>
    string Description { get; }

    int Fps { get; }

    int BitrateKbps { get; }

    /// <summary>Raised (on the encoder's output thread) whenever SPS/PPS change; the SPS is already rewritten.</summary>
    event Action<byte[], byte[]>? ParameterSetsChanged;

    /// <summary>Throws when no encoder could be created.</summary>
    void Start();

    void Stop();

    void ForceKeyframe();

    void Update(int fps, int bitrateKbps);

    /// <summary>Submits a frame. An encoder that keeps it past this call retains it.</summary>
    void Encode(VideoFrame frame, ulong ptsUs);

    /// <summary>Returns and resets counters (for periodic logging).</summary>
    EncoderStats TakeStats();
}

/// <summary>
/// The shared half of every encoder: the force-keyframe flag, counters, and turning raw output into
/// wire access units (SPS rewrite, VIDEO_CONFIG on change, self-contained keyframes). Subclasses call
/// <see cref="Deliver"/> from one output thread.
/// </summary>
public abstract class VideoEncoderBase : IVideoEncoder
{
    private readonly Lock _gate = new();
    private readonly Action<EncodedFrame> _onFrame;
    private readonly AccessUnitAssembler _assembler = new();
    private EncoderStats _stats;
    private bool _forceKeyframeNext = true;

    protected VideoEncoderBase(EncoderSettings settings, Action<EncodedFrame> onFrame)
    {
        Width = settings.Width;
        Height = settings.Height;
        Fps = settings.Fps;
        BitrateKbps = settings.BitrateKbps;
        _onFrame = onFrame;
        _assembler.ParameterSetsChanged += (sps, pps) => ParameterSetsChanged?.Invoke(sps, pps);
        _assembler.Warning += message => Log.Warn(message);
    }

    public int Width { get; }

    public int Height { get; }

    public int Fps { get; private set; }

    public int BitrateKbps { get; private set; }

    public abstract string Description { get; }

    public event Action<byte[], byte[]>? ParameterSetsChanged;

    public (byte[] Sps, byte[] Pps)? LatestParameterSets
    {
        get
        {
            lock (_gate) return _assembler.ParameterSets;
        }
    }

    public abstract void Start();

    public abstract void Stop();

    public abstract void Encode(VideoFrame frame, ulong ptsUs);

    public void ForceKeyframe()
    {
        lock (_gate) _forceKeyframeNext = true;
    }

    public virtual void Update(int fps, int bitrateKbps)
    {
        Fps = fps;
        BitrateKbps = bitrateKbps;
        ApplyRate();
        Log.Info($"Encoder diperbarui: {fps} fps, {bitrateKbps} kbps");
    }

    public EncoderStats TakeStats()
    {
        lock (_gate)
        {
            var stats = _stats;
            _stats = default;
            return stats;
        }
    }

    public void Dispose()
    {
        Stop();
        GC.SuppressFinalize(this);
    }

    /// <summary>Applies Fps/BitrateKbps to a running encoder.</summary>
    protected abstract void ApplyRate();

    /// <summary>Takes the force-keyframe request for the frame being submitted.</summary>
    protected bool TakeForceKeyframe()
    {
        lock (_gate)
        {
            var force = _forceKeyframeNext;
            _forceKeyframeNext = false;
            return force;
        }
    }

    /// <summary>
    /// The rate controller skipped a frame on purpose: it never became a reference, so the tablet
    /// decodes on. Only a skipped keyframe that was asked for has to be asked for again.
    /// </summary>
    protected void NoteSkipped(bool wasForcedKeyframe)
    {
        lock (_gate) _stats.Dropped++;
        if (wasForcedKeyframe) ForceKeyframe();
    }

    /// <summary>An encoder error may have lost a reference frame: the next frame must be an IDR.</summary>
    protected void NoteFailed()
    {
        lock (_gate) _stats.Dropped++;
        ForceKeyframe();
    }

    /// <summary>Feed out-of-band parameter sets (avcC, MF_MT_MPEG_SEQUENCE_HEADER).</summary>
    protected void SetParameterSets(byte[] sps, byte[] pps)
    {
        lock (_gate) _assembler.SetParameterSets(sps, pps);
    }

    /// <summary>Hands one encoded picture (raw NAL units, no start codes) to the session.</summary>
    protected void Deliver(IReadOnlyList<byte[]> nals, bool? keyframeHint, ulong ptsUs, ulong submittedNs)
    {
        (byte[] Data, bool IsKeyframe)? unit;
        lock (_gate) unit = _assembler.Assemble(nals, keyframeHint);
        if (unit is not { } access || access.Data.Length == 0) return;
        var latencyUs = unchecked(MonotonicClock.NowNs - submittedNs) / 1_000;
        lock (_gate)
        {
            _stats.Frames++;
            _stats.Bytes += access.Data.Length;
            _stats.EncodeLatencyUsTotal += latencyUs;
            if (access.IsKeyframe) _stats.Keyframes++;
        }
        _onFrame(new EncodedFrame(access.Data, access.IsKeyframe, ptsUs, latencyUs));
    }
}

/// <summary>
/// Where the captured screen sits: <see cref="DesktopBounds"/> in virtual-desktop pixels, and
/// <see cref="ContentRect"/> inside the video frame (letterboxed when the aspect ratios differ).
/// </summary>
public readonly record struct DisplayTarget(RectD DesktopBounds, RectD ContentRect)
{
    /// <summary>Maps a point in video pixels to the desktop, clamped onto the captured monitor.</summary>
    public PointD ToDesktop(PointD video)
    {
        var u = ContentRect.Width > 0 ? (video.X - ContentRect.X) / ContentRect.Width : 0;
        var v = ContentRect.Height > 0 ? (video.Y - ContentRect.Y) / ContentRect.Height : 0;
        u = Math.Clamp(u, 0, 1);
        v = Math.Clamp(v, 0, 1);
        return new PointD(
            DesktopBounds.X + Math.Min(u * DesktopBounds.Width, Math.Max(0, DesktopBounds.Width - 1)),
            DesktopBounds.Y + Math.Min(v * DesktopBounds.Height, Math.Max(0, DesktopBounds.Height - 1)));
    }

    /// <summary>The largest rect with the source's aspect ratio that fits the video, centred (even-aligned).</summary>
    public static RectD Letterbox(int sourceWidth, int sourceHeight, int videoWidth, int videoHeight)
    {
        if (sourceWidth <= 0 || sourceHeight <= 0) return new RectD(0, 0, videoWidth, videoHeight);
        var scale = Math.Min((double)videoWidth / sourceWidth, (double)videoHeight / sourceHeight);
        var width = Math.Min(videoWidth, (int)Math.Round(sourceWidth * scale / 2) * 2);
        var height = Math.Min(videoHeight, (int)Math.Round(sourceHeight * scale / 2) * 2);
        var x = (videoWidth - width) / 2 / 2 * 2;
        var y = (videoHeight - height) / 2 / 2 * 2;
        return new RectD(x, y, width, height);
    }
}

/// <summary>Screen capture. Frames arrive on the queue given to <see cref="Start"/>, one reference each.</summary>
public interface IFrameSource : IDisposable
{
    string Description { get; }

    /// <summary>What the frames show, for touch input (null for synthetic frames).</summary>
    DisplayTarget? Target { get; }

    /// <summary>Raised (any thread) when capture stopped on its own, with a reason for the log.</summary>
    event Action<string>? Stopped;

    void Start(SerialQueue queue, Action<VideoFrame> onFrame);

    void Stop();

    void UpdateFps(int fps);
}

public enum InjectorMode
{
    /// <summary>Touches are ignored.</summary>
    Off,

    /// <summary>Touches become real mouse, keyboard and gesture events.</summary>
    Post,

    /// <summary>Touches are only described in the log (--test-pattern).</summary>
    DryRun,
}

/// <summary>Turns the tablet's input messages into events on this computer. Called on the control queue.</summary>
public interface IInputInjector
{
    void SetMode(InjectorMode mode);

    void SetTarget(DisplayTarget? target);

    /// <summary>Releases anything still held (a finger down must not leave a button pressed).</summary>
    void Reset();

    /// <summary>Raised when a text field took focus, so the tablet can open its keyboard.</summary>
    event Action? TextInputFocused;

    void Handle(InputPointerPayload pointer);

    void Handle(InputScrollPayload scroll);

    void Handle(InputSwipePayload swipe);

    void Handle(InputSwipeTrackPayload track);

    void Handle(InputMoveRelPayload moveRel);

    void Handle(InputTextPayload text);

    void Handle(InputKeyPayload key);

    void Handle(InputHardwareKeyPayload key);

    void Handle(InputMouseRelPayload mouse);
}

/// <summary>Bonjour / DNS-SD registration of the control port.</summary>
public interface IServiceAdvertiser : IDisposable
{
    void Start(string name, string serviceType, ushort port, IReadOnlyDictionary<string, string> txt);

    void Stop();
}

/// <summary>A display attached to the desktop that the host can capture.</summary>
public sealed record DisplayInfo(
    string DeviceName,
    string Description,
    string AdapterName,
    int Left,
    int Top,
    int Width,
    int Height,
    bool IsPrimary,
    bool IsVirtual)
{
    public const string PrimarySelection = "primary";
    public const string AutoExtendSelection = "auto-extend";
}

/// <summary>An audio output device that can receive the tablet microphone stream (e.g. VB-CABLE Input).</summary>
public sealed record AudioDeviceInfo(string Id, string Name, bool IsVirtualCable);

/// <summary>System audio loopback capture. Buffers arrive on the audio capture thread.</summary>
public interface IAudioCapture : IDisposable
{
    event Action<string>? Stopped;

    void Start(Action<byte[], int, int, int, bool> onPcm);

    void Stop();
}

/// <summary>Plays decoded 16 kHz mono tablet microphone audio into a host audio endpoint.</summary>
public interface IMicOutput : IDisposable
{
    string DeviceName { get; }

    bool IsRunning { get; }

    void Start();

    void Enqueue(short[] mono16kSamples, uint seq);

    void Stop();
}

/// <summary>What differs between Windows and the developer's machine.</summary>
public interface IHostPlatform
{
    /// <summary>A short name for the log ("Windows 11 x64", "macOS (dev)").</summary>
    string Name { get; }

    /// <summary>Whether input injection is allowed right now (always true on Windows).</summary>
    bool InputPermitted { get; }

    /// <summary>Whether <see cref="CreateScreenCapture"/> can return a capture here.</summary>
    bool CanCaptureScreen { get; }

    /// <summary>Whether this computer's sound can be streamed to the tablet.</summary>
    bool SupportsSystemAudio { get; }

    /// <summary>Whether the tablet's microphone can be played into a host audio endpoint.</summary>
    bool SupportsMicOutput => false;

    /// <summary>Additional <see cref="HostInputFeatures"/> bits advertised to capable tablets.</summary>
    HostInputFeatures ExtraInputFeatures => HostInputFeatures.None;

    /// <summary>Selected monitor device name, or "primary" / "auto-extend".</summary>
    string? SelectedDisplay => null;

    void SelectDisplay(string? deviceName)
    {
    }

    IReadOnlyList<DisplayInfo> ListDisplays() => [];

    IReadOnlyList<AudioDeviceInfo> ListAudioOutputs() => [];

    IVideoEncoder CreateEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame);

    /// <summary>A capture of the screen the tablet shows, or null where there is none (dev machines).</summary>
    IFrameSource? CreateScreenCapture(int width, int height, int fps);

    IAudioCapture? CreateAudioCapture() => null;

    IMicOutput? CreateMicOutput(string? deviceId = null) => null;

    IInputInjector CreateInputInjector(int videoWidth, int videoHeight);

    IServiceAdvertiser? CreateAdvertiser();

    /// <summary>Keeps the displays awake while the tablet shows the screen.</summary>
    void SetDisplayKeepAwake(bool keepAwake);

    /// <summary>
    /// Marks the UDP video flow for Wi-Fi QoS where the OS needs more than IP_TOS (qWAVE). Returns what
    /// undoes it, disposed before the socket closes, or null.
    /// </summary>
    IDisposable? ConfigureVideoSocket(Socket socket, IPEndPoint destination);
}
