using System.Runtime.InteropServices;
using SharpGen.Runtime;
using TabMon.Core;
using TabMon.Host;
using Vortice.Direct3D11;
using Vortice.MediaFoundation;

namespace TabMon.Windows;

/// <summary>Media Foundation, started once per process.</summary>
internal static class MfRuntime
{
    private static readonly Lock Gate = new();
    private static bool _started;
    private static string? _failure;

    /// <summary>False, with the reason, where Media Foundation is missing (Windows N, Server without the feature).</summary>
    public static bool EnsureStarted(out string? failure)
    {
        lock (Gate)
        {
            if (!_started && _failure is null)
            {
                try
                {
                    MediaFactory.MFStartup(useLightVersion: true).CheckError();
                    _started = true;
                }
                catch (Exception e) when (e is DllNotFoundException or EntryPointNotFoundException or SharpGenException)
                {
                    _failure = e.Message.Trim();
                }
            }
            failure = _failure;
            return _started;
        }
    }
}

internal static class MfGuids
{
    /// <summary>MF_LOW_LATENCY.</summary>
    public static readonly Guid LowLatency = SinkWriterAttributeKeys.LowLatency;

    /// <summary>MFT_ENUM_ADAPTER_LUID (MFTEnum2): only the encoders of this GPU.</summary>
    public static readonly Guid AdapterLuid = new("1d39518c-e220-4da8-a07f-ba172552d6b1");

    // ICodecAPI properties (codecapi.h).
    public static readonly Guid LowLatencyMode = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");
    public static readonly Guid RateControlMode = new("1c0608e9-370c-4710-8a58-cb6181c42423");
    public static readonly Guid MeanBitRate = new("f7222374-2144-4815-b550-a37f8e12ee52");
    public static readonly Guid GopSize = new("95f31b26-95a4-41aa-9303-246a7fc6eef1");
    public static readonly Guid BPictureCount = new("8d390aac-dc5c-4200-b57f-814d04babab2");
    public static readonly Guid MaxNumRefFrame = new("964829ed-94f9-43b4-b74d-ef40944b69a0");
    public static readonly Guid CabacEnable = new("ee6cad62-d305-4248-a50e-e1b255f7caf8");
    public static readonly Guid ForceKeyFrame = new("398c1b98-8353-475a-9ef2-8f265d260345");
}

/// <summary>ICodecAPI::SetValue through the vtable (Vortice does not wrap ICodecAPI).</summary>
internal sealed unsafe class CodecApi : IDisposable
{
    private const ushort VtBool = 11;
    private const ushort VtUi4 = 19;
    private const int SetValueSlot = 9;
    private static readonly Guid Iid = new("901db4c7-31ce-41a2-85dc-8fa0bf41b8da");
    private nint _pointer;

    private CodecApi(nint pointer) => _pointer = pointer;

    public static CodecApi? From(ComObject target) =>
        Marshal.QueryInterface(target.NativePointer, in Iid, out var pointer) >= 0 && pointer != 0 ? new CodecApi(pointer) : null;

    public bool TrySet(Guid api, uint value) => SetValue(api, new Variant { Type = VtUi4, UInt32 = value });

    public bool TrySet(Guid api, bool value) => SetValue(api, new Variant { Type = VtBool, Bool = value ? (short)-1 : (short)0 });

    public void Dispose()
    {
        if (_pointer == 0) return;
        Marshal.Release(_pointer);
        _pointer = 0;
    }

    private bool SetValue(Guid api, Variant value)
    {
        if (_pointer == 0) return false;
        var vtable = *(nint**)_pointer;
        var setValue = (delegate* unmanaged[Stdcall]<nint, Guid*, Variant*, int>)vtable[SetValueSlot];
        return setValue(_pointer, &api, &value) >= 0;
    }

    /// <summary>VARIANT (24 bytes on 64-bit Windows).</summary>
    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct Variant
    {
        [FieldOffset(0)]
        public ushort Type;

        [FieldOffset(8)]
        public uint UInt32;

        [FieldOffset(8)]
        public short Bool;
    }
}

/// <summary>
/// H.264 through a Media Foundation transform: the GPU's own encoder (asynchronous, fed D3D11
/// textures straight from capture) where there is one, else Microsoft's software encoder (fed
/// memory). Tuned like the Mac's VideoToolbox session: low-latency mode, CBR, no B-frames, one
/// reference frame, a 10 s GOP with IDRs on demand, BT.601 limited range.
/// </summary>
internal sealed unsafe class MediaFoundationEncoder : VideoEncoderBase
{
    private const int TransformNeedMoreInput = unchecked((int)0xC00D6D72);
    private const int TransformStreamChange = unchecked((int)0xC00D6D61);
    private const int ProcessOutputSlot = 25;
    private const uint ProfileConstrainedBaseline = 256; // eAVEncH264VProfile_ConstrainedBase
    private const uint ProfileBaseline = 66;
    private const uint PrimariesSmpte170M = 5; // MFVideoPrimaries_SMPTE170M
    private const uint TransferBt709 = 5; // MFVideoTransFunc_709
    private const int UploadPoolCapacity = 4;

    /// <summary>
    /// Inputs kept for an encoder that loses timestamps: past this many, the oldest is let go anyway, so
    /// the capture's texture pool (6) never runs dry.
    /// </summary>
    private const int MaxPending = 5;

    private readonly D3DContext? _d3d;
    private readonly bool _allowHardware;
    private readonly Lock _mftGate = new();
    private readonly Queue<Pending> _pending = new();
    private IMFTransform? _transform;
    private IMFActivate? _activate;
    private IMFDXGIDeviceManager? _deviceManager;
    private CodecApi? _codecApi;
    private Thread? _eventThread;
    private IMFMediaEventGenerator? _events;
    private Nv12TexturePool? _uploadPool;
    private (VideoFrame Frame, ulong PtsUs, bool Forced)? _held;
    private string _name = "Media Foundation";
    private bool _async;
    private bool _d3dAware;
    private bool _hardware;
    private bool _providesSamples;
    private int _outputBufferSize;
    private int _needInput;
    private int _configuredFps;
    private volatile bool _running;
    private volatile bool _restart;
    private bool _warnedSize;

    /// <param name="d3d">The capture's device: hardware encoders must be on the same GPU. Null for software only.</param>
    public MediaFoundationEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame, D3DContext? d3d, bool allowHardware = true) : base(settings, onFrame)
    {
        _d3d = d3d;
        _allowHardware = allowHardware;
    }

    public override string Description => _name;

    /// <summary>Whether a GPU encoder is in use (else Microsoft's software encoder).</summary>
    public bool IsHardware => _hardware;

    public override void Start()
    {
        if (_running) return;
        if (!MfRuntime.EnsureStarted(out var failure)) throw new InvalidOperationException($"Media Foundation tidak tersedia ({failure})");
        Open();
        _running = true;
        Log.Info($"Encoder H.264 siap: {Width}x{Height} @ {Fps} fps, {BitrateKbps} kbps ({Description})");
    }

    public override void Stop()
    {
        _running = false;
        Close();
    }

    public override void Encode(VideoFrame frame, ulong ptsUs)
    {
        if (!_running) return;
        if (_restart && !Restart()) return;
        var forced = TakeForceKeyframe();
        if (frame.Width != Width || frame.Height != Height)
        {
            if (!_warnedSize)
            {
                _warnedSize = true;
                Log.Warn($"Frame {frame.Width}x{frame.Height} tidak cocok dengan encoder {Width}x{Height}; dilewati.");
            }
            NoteSkipped(forced);
            return;
        }
        frame.Retain();
        List<Ready>? ready = null;
        (VideoFrame Frame, ulong PtsUs, bool Forced)? replaced = null;
        lock (_mftGate)
        {
            if (_transform is null)
            {
                frame.Dispose();
                return;
            }
            if (!_async)
            {
                Submit(frame, ptsUs, forced);
                ready = Drain();
            }
            else if (_needInput > 0)
            {
                _needInput--;
                Submit(frame, ptsUs, forced);
            }
            else
            {
                // The encoder has not asked for input yet: hold only the newest frame.
                replaced = _held;
                _held = (frame, ptsUs, forced || (replaced?.Forced ?? false));
            }
        }
        if (replaced is { } old)
        {
            old.Frame.Dispose();
            NoteSkipped(wasForcedKeyframe: false);
        }
        DeliverAll(ready);
    }

    /// <summary>A new bitrate goes to the running encoder; a new fps needs a new one (next frame).</summary>
    protected override void ApplyRate()
    {
        if (Fps != _configuredFps)
        {
            _restart = true;
            return;
        }
        bool applied;
        lock (_mftGate) applied = _codecApi?.TrySet(MfGuids.MeanBitRate, (uint)(BitrateKbps * 1000)) ?? false;
        if (!applied) _restart = true;
    }

    private bool Restart()
    {
        _restart = false;
        Close();
        try
        {
            Open();
            ForceKeyframe();
            return true;
        }
        catch (InvalidOperationException e)
        {
            Log.Error($"Encoder gagal dibuat ulang: {e.Message}");
            _running = false;
            return false;
        }
    }

    // MARK: - Choosing and configuring the transform

    private sealed record Candidate(IMFActivate Activate, string Name, bool Hardware);

    /// <summary>
    /// How much of the Mac's tuning an encoder is asked for. Some take every setting and then fail to
    /// start streaming with a bare E_FAIL, so each level asks for less, on a fresh transform.
    /// </summary>
    private enum Tuning
    {
        /// <summary>Constrained Baseline, CBR, low latency, a 10 s GOP, no B-frames, one reference, CAVLC.</summary>
        Full,

        /// <summary>The same in plain Baseline (66).</summary>
        Baseline,

        /// <summary>Baseline, low latency and CBR at the bitrate; GOP and references are the encoder's.</summary>
        RateOnly,

        /// <summary>Baseline at the media type's bitrate; everything else is the encoder's own.</summary>
        Defaults,
    }

    private static string Describe(Tuning tuning) => tuning switch
    {
        Tuning.Full => "pengaturan penuh",
        Tuning.Baseline => "profil Baseline",
        Tuning.RateOnly => "hanya latensi rendah + CBR",
        _ => "pengaturan bawaan encoder",
    };

    private void Open()
    {
        var candidates = new List<Candidate>();
        if (_allowHardware && _d3d is { VideoSupport: true, IsSoftware: false }) candidates.AddRange(Enumerate(hardware: true));
        candidates.AddRange(Enumerate(hardware: false));
        var errors = new List<string>();
        Candidate? chosen = null;
        try
        {
            foreach (var candidate in candidates)
            {
                if (TryConfigure(candidate, out var error))
                {
                    chosen = candidate;
                    break;
                }
                errors.Add($"{candidate.Name}: {error}");
            }
        }
        finally
        {
            // The chosen one's activation object is ours until Close; the rest go now.
            foreach (var candidate in candidates)
            {
                if (!ReferenceEquals(candidate, chosen)) candidate.Activate.Dispose();
            }
        }
        if (chosen is null)
        {
            throw new InvalidOperationException(errors.Count == 0
                ? "tidak ada encoder H.264 Media Foundation di komputer ini"
                : "semua encoder H.264 Media Foundation gagal: " + string.Join("; ", errors));
        }
        foreach (var error in errors) Log.Warn($"Encoder dilewati: {error}");
    }

    /// <summary>Configures the candidate at the first tuning level it starts with; else why each failed.</summary>
    private bool TryConfigure(Candidate candidate, out string error)
    {
        var failures = new List<string>();
        foreach (var tuning in Enum.GetValues<Tuning>())
        {
            try
            {
                Configure(candidate, tuning);
                if (failures.Count > 0) Log.Info($"Encoder {candidate.Name} jalan dengan {Describe(tuning)}; ditolak: {string.Join("; ", failures)}.");
                error = "";
                return true;
            }
            catch (Exception e) when (e is SharpGenException or InvalidOperationException or COMException)
            {
                failures.Add($"{Describe(tuning)} → {e.Message.Trim()}");
                Close(releaseActivate: false); // the activation object makes a fresh transform for the next level
                if (e is StepFailedException { Step: "ActivateObject" }) break; // no tuning helps an encoder that will not load
            }
        }
        error = string.Join("; ", failures);
        return false;
    }

    private List<Candidate> Enumerate(bool hardware)
    {
        var input = new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.NV12 };
        var output = new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.H264 };
        var flags = hardware
            ? (uint)(EnumFlag.EnumFlagHardware | EnumFlag.EnumFlagSortandfilter)
            : (uint)(EnumFlag.EnumFlagSyncmft | EnumFlag.EnumFlagSortandfilter);
        var list = new List<Candidate>();
        nint array = 0;
        uint count = 0;
        var byAdapter = false;
        try
        {
            if (hardware && _d3d is not null)
            {
                // Only the encoders of the GPU the frames are on (a laptop's other GPU cannot read them).
                try
                {
                    using var attributes = MediaFactory.MFCreateAttributes(1);
                    attributes.Set(MfGuids.AdapterLuid, (ulong)_d3d.Luid);
                    MediaFactory.MFTEnum2(TransformCategoryGuids.VideoEncoder, flags, input, output, attributes, out array, out count);
                    byAdapter = count > 0;
                }
                catch (Exception e) when (e is SharpGenException or EntryPointNotFoundException)
                {
                    count = 0;
                }
            }
            if (count == 0)
            {
                if (array != 0) Marshal.FreeCoTaskMem(array);
                array = 0;
                MediaFactory.MFTEnumEx(TransformCategoryGuids.VideoEncoder, flags, input, output, out array, out count);
            }
            for (var i = 0; i < (int)count; i++)
            {
                var activate = new IMFActivate(Marshal.ReadIntPtr(array, i * IntPtr.Size));
                if (hardware && !byAdapter && !SameVendor(activate))
                {
                    activate.Dispose();
                    continue;
                }
                list.Add(new Candidate(activate, FriendlyName(activate, hardware), hardware));
            }
        }
        catch (SharpGenException e)
        {
            Log.Debug($"Daftar encoder {(hardware ? "hardware" : "software")} gagal dibaca: {e.Message.Trim()}");
        }
        finally
        {
            if (array != 0) Marshal.FreeCoTaskMem(array);
        }
        return list;
    }

    private bool SameVendor(IMFActivate activate)
    {
        try
        {
            var vendor = activate.GetAllocatedString(TransformAttributeKeys.MftEnumHardwareVendorIdAttribute);
            return string.IsNullOrEmpty(vendor) || vendor.Equals($"VEN_{_d3d!.VendorId:X4}", StringComparison.OrdinalIgnoreCase);
        }
        catch (SharpGenException)
        {
            return true;
        }
    }

    private static string FriendlyName(IMFActivate activate, bool hardware)
    {
        try
        {
            if (activate.GetAllocatedString(TransformAttributeKeys.MftFriendlyNameAttribute) is { Length: > 0 } name) return name.Trim();
        }
        catch (SharpGenException)
        {
        }
        return hardware ? "encoder H.264 GPU" : "Microsoft H.264";
    }

    private void Configure(Candidate candidate, Tuning tuning)
    {
        _activate = candidate.Activate;
        _hardware = candidate.Hardware;
        var transform = Step("ActivateObject", () => candidate.Activate.ActivateObject<IMFTransform>());
        _transform = transform;
        ReadTransformAttributes(transform, lowLatency: tuning != Tuning.Defaults);
        if (_d3dAware) AttachDevice(transform);
        _codecApi = CodecApi.From(transform);
        ApplyCodecSettings(tuning);
        uint[] profiles = tuning == Tuning.Full ? [ProfileConstrainedBaseline, ProfileBaseline] : [ProfileBaseline];
        Step("SetOutputType", () => SetOutputType(profiles));
        Step("SetInputType", SetInputType);
        ReadSequenceHeader();
        Step("GetOutputStreamInfo", ReadOutputStreamInfo);
        // No flush before the first frame: there is nothing to flush.
        Step("MFT_MESSAGE_NOTIFY_BEGIN_STREAMING", () => transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, 0));
        Step("MFT_MESSAGE_NOTIFY_START_OF_STREAM", () => transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, 0));
        _configuredFps = Fps;
        _name = $"Media Foundation {candidate.Name} ({(candidate.Hardware ? "hardware" : "software")}{(_d3dAware ? ", tekstur GPU" : "")}{(tuning == Tuning.Full ? "" : ", " + Describe(tuning))})";
        if (_async)
        {
            var events = Step("IMFMediaEventGenerator", transform.QueryInterface<IMFMediaEventGenerator>);
            _events = events;
            _needInput = 0;
            _eventThread = new Thread(() => EventLoop(events)) { IsBackground = true, Name = "tabmon.mft.events", Priority = ThreadPriority.AboveNormal };
            _eventThread.Start();
        }
    }

    /// <summary>Whether the transform is asynchronous (then unlocked) and takes textures; asks for low latency.</summary>
    private void ReadTransformAttributes(IMFTransform transform, bool lowLatency)
    {
        _async = false;
        _d3dAware = false;
        IMFAttributes attributes;
        try
        {
            attributes = transform.Attributes;
        }
        catch (SharpGenException)
        {
            return; // no attribute store: a plain synchronous transform, fed from memory
        }
        using (attributes)
        {
            _async = attributes.GetUInt32(TransformAttributeKeys.TransformAsync, out var isAsync).Success && isAsync != 0;
            if (_async) Step("MF_TRANSFORM_ASYNC_UNLOCK", () => attributes.Set(TransformAttributeKeys.TransformAsyncUnlock, 1u).CheckError());
            // Textures only on a device that can do D3D11 video: WARP (a VM, a server) cannot, and an
            // encoder handed one fails with E_FAIL instead of falling back to memory by itself.
            _d3dAware = _d3d is { VideoSupport: true } && attributes.GetUInt32(TransformAttributeKeys.D3D11Aware, out var aware).Success && aware != 0;
            if (lowLatency) attributes.Set(MfGuids.LowLatency, 1u);
        }
    }

    /// <summary>Gives the encoder the capture's device; one that refuses it is fed from memory instead.</summary>
    private void AttachDevice(IMFTransform transform)
    {
        try
        {
            _deviceManager = MediaFactory.MFCreateDXGIDeviceManager();
            _deviceManager.ResetDevice(_d3d!.Device).CheckError();
            transform.ProcessMessage(TMessageType.MessageSetD3DManager, (nuint)_deviceManager.NativePointer);
        }
        catch (SharpGenException e)
        {
            Log.Info($"Encoder menolak tekstur GPU ({Describe(e)}); frame diberikan lewat memori.");
            _d3dAware = false;
            _deviceManager?.Dispose();
            _deviceManager = null;
        }
    }

    /// <summary>A configuration step that failed, by name: Media Foundation's E_FAIL says nothing by itself.</summary>
    private sealed class StepFailedException(string step, SharpGenException inner)
        : InvalidOperationException($"{step}: {Describe(inner)}", inner)
    {
        public string Step { get; } = step;
    }

    private static T Step<T>(string name, Func<T> step)
    {
        try
        {
            return step();
        }
        catch (SharpGenException e)
        {
            throw new StepFailedException(name, e);
        }
    }

    private static void Step(string name, Action step) => Step<object?>(name, () =>
    {
        step();
        return null;
    });

    private static string Describe(SharpGenException e) => $"0x{e.ResultCode.Code:X8} {e.ResultCode.Description.Trim()}";

    private void ApplyCodecSettings(Tuning tuning)
    {
        if (tuning == Tuning.Defaults) return;
        if (_codecApi is null)
        {
            Log.Warn("Encoder tanpa ICodecAPI: memakai pengaturan bawaannya.");
            return;
        }
        var refused = new List<string>();
        void Set(Guid api, uint value, string what)
        {
            if (!_codecApi.TrySet(api, value)) refused.Add(what);
        }
        if (!_codecApi.TrySet(MfGuids.LowLatencyMode, true)) refused.Add("mode latensi rendah");
        Set(MfGuids.RateControlMode, 0, "CBR"); // eAVEncCommonRateControlMode_CBR
        Set(MfGuids.MeanBitRate, (uint)(BitrateKbps * 1000), "bitrate");
        if (tuning is Tuning.Full or Tuning.Baseline)
        {
            Set(MfGuids.GopSize, (uint)(Fps * 10), "GOP 10 detik");
            Set(MfGuids.BPictureCount, 0, "tanpa B-frame");
            Set(MfGuids.MaxNumRefFrame, 1, "1 reference frame");
            if (!_codecApi.TrySet(MfGuids.CabacEnable, false)) refused.Add("CAVLC");
        }
        if (refused.Count > 0) Log.Info($"Encoder menolak pengaturan: {string.Join(", ", refused)} (memakai bawaannya).");
    }

    /// <summary>
    /// H.264 out, trying each profile in turn. Older encoders only know Baseline (66), which without
    /// FMO/ASO decodes the same as Constrained Baseline.
    /// </summary>
    private void SetOutputType(uint[] profiles)
    {
        for (var i = 0; i < profiles.Length; i++)
        {
            using var type = MediaFactory.MFCreateMediaType();
            type.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
            type.Set(MediaTypeAttributeKeys.Subtype, VideoFormatGuids.H264);
            type.Set(MediaTypeAttributeKeys.AvgBitrate, (uint)(BitrateKbps * 1000));
            type.Set(MediaTypeAttributeKeys.Mpeg2Profile, profiles[i]);
            FillVideo(type);
            try
            {
                _transform!.SetOutputType(0, type, 0);
                return;
            }
            catch (SharpGenException) when (i < profiles.Length - 1)
            {
            }
        }
    }

    private void SetInputType()
    {
        // The encoder's own NV12 type first (hardware encoders fill in what they need), else a plain one.
        for (var index = 0; ; index++)
        {
            IMFMediaType available;
            try
            {
                available = _transform!.GetInputAvailableType(0, index);
            }
            catch (SharpGenException)
            {
                break;
            }
            using (available)
            {
                if (available.GetGUID(MediaTypeAttributeKeys.Subtype, out var subtype).Failure || subtype != VideoFormatGuids.NV12) continue;
                FillVideo(available);
                try
                {
                    _transform.SetInputType(0, available, 0);
                    return;
                }
                catch (SharpGenException e)
                {
                    Log.Debug($"Encoder menolak tipe NV12 miliknya sendiri ({Describe(e)}); mencoba tipe biasa.");
                    break;
                }
            }
        }
        using var type = MediaFactory.MFCreateMediaType();
        type.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
        type.Set(MediaTypeAttributeKeys.Subtype, VideoFormatGuids.NV12);
        FillVideo(type);
        _transform!.SetInputType(0, type, 0);
    }

    private void FillVideo(IMFMediaType type)
    {
        type.Set(MediaTypeAttributeKeys.FrameSize, Pack(Width, Height));
        type.Set(MediaTypeAttributeKeys.FrameRate, Pack(Fps, 1));
        type.Set(MediaTypeAttributeKeys.PixelAspectRatio, Pack(1, 1));
        type.Set(MediaTypeAttributeKeys.InterlaceMode, (uint)VideoInterlaceMode.Progressive);
        type.Set(MediaTypeAttributeKeys.VideoNominalRange, (uint)NominalRange.Range16_235);
        type.Set(MediaTypeAttributeKeys.YuvMatrix, (uint)VideoTransferMatrix.Bt601);
        type.Set(MediaTypeAttributeKeys.VideoPrimaries, PrimariesSmpte170M);
        type.Set(MediaTypeAttributeKeys.TransferFunction, TransferBt709);
    }

    private static ulong Pack(int high, int low) => ((ulong)(uint)high << 32) | (uint)low;

    /// <summary>SPS/PPS from MF_MT_MPEG_SEQUENCE_HEADER, where the encoder publishes them before the first frame.</summary>
    private void ReadSequenceHeader()
    {
        try
        {
            using var type = _transform!.GetOutputCurrentType(0);
            if (type.GetBlobSize(MediaTypeAttributeKeys.MpegSequenceHeader, out var size).Failure || size == 0) return;
            byte[]? sps = null, pps = null;
            foreach (var nal in AnnexB.NalUnits(type.GetBlob(MediaTypeAttributeKeys.MpegSequenceHeader)))
            {
                if (AnnexB.NalType(nal) == AnnexB.NalSps) sps = nal;
                else if (AnnexB.NalType(nal) == AnnexB.NalPps) pps = nal;
            }
            if (sps is not null && pps is not null) SetParameterSets(sps, pps);
        }
        catch (SharpGenException)
        {
        }
    }

    private void ReadOutputStreamInfo()
    {
        var info = _transform!.GetOutputStreamInfo(0);
        const int provides = (int)(OutputStreamInfoFlags.OutputStreamProvidesSamples | OutputStreamInfoFlags.OutputStreamCanProvideSamples);
        _providesSamples = (info.Flags & provides) != 0;
        _outputBufferSize = Math.Max(info.Size, Width * Height);
    }

    /// <param name="releaseActivate">
    /// False between tuning levels: the activation object stays its candidate's, ready to make a fresh
    /// transform (ShutdownObject lets go of the old one).
    /// </param>
    private void Close(bool releaseActivate = true)
    {
        Thread? thread;
        IMFMediaEventGenerator? events;
        lock (_mftGate)
        {
            if (_transform is not null)
            {
                try
                {
                    _transform.ProcessMessage(TMessageType.MessageNotifyEndOfStream, 0);
                    _transform.ProcessMessage(TMessageType.MessageNotifyEndStreaming, 0);
                    _transform.ProcessMessage(TMessageType.MessageCommandFlush, 0);
                }
                catch (SharpGenException)
                {
                }
                if (_async)
                {
                    // An asynchronous encoder's event queue only lets go once it is shut down.
                    using var shutdown = _transform.QueryInterfaceOrNull<IMFShutdown>();
                    try
                    {
                        shutdown?.Shutdown();
                    }
                    catch (SharpGenException)
                    {
                    }
                }
            }
            thread = _eventThread;
            events = _events;
            _eventThread = null;
            _events = null;
        }
        thread?.Join(TimeSpan.FromSeconds(2));
        events?.Dispose();
        lock (_mftGate)
        {
            _codecApi?.Dispose();
            _codecApi = null;
            _transform?.Dispose();
            _transform = null;
            if (_activate is not null)
            {
                try
                {
                    _activate.ShutdownObject();
                }
                catch (SharpGenException)
                {
                }
                if (releaseActivate) _activate.Dispose();
                _activate = null;
            }
            _deviceManager?.Dispose();
            _deviceManager = null;
            while (_pending.TryDequeue(out var pending)) pending.Keep?.Dispose();
            if (_held is { } held) held.Frame.Dispose();
            _held = null;
            _needInput = 0;
            _uploadPool?.Dispose();
            _uploadPool = null;
        }
    }

    // MARK: - Frames in, access units out (all under _mftGate)

    private readonly record struct Pending(ulong PtsUs, ulong SubmittedNs, IDisposable? Keep);

    private sealed record Ready(List<byte[]> Nals, bool? Keyframe, ulong PtsUs, ulong SubmittedNs);

    /// <summary>Hands one frame reference to the encoder (or drops it); never throws.</summary>
    private void Submit(VideoFrame frame, ulong ptsUs, bool forced)
    {
        IMFSample? sample = null;
        IDisposable? keep = null;
        var frameKept = false;
        try
        {
            sample = BuildSample(frame, out keep);
            frameKept = ReferenceEquals(keep, frame);
            if (sample is null)
            {
                NoteSkipped(forced);
                return;
            }
            sample.SampleTime = (long)ptsUs * 10;
            sample.SampleDuration = 10_000_000L / Math.Max(1, Fps);
            if (forced) _codecApi?.TrySet(MfGuids.ForceKeyFrame, 1u);
            _transform!.ProcessInput(0, sample, 0);
            _pending.Enqueue(new Pending(ptsUs, MonotonicClock.NowNs, keep));
            keep = null; // the encoder has it until its output comes back
        }
        catch (SharpGenException e)
        {
            Log.Debug($"Encoder menolak frame: {e.Message.Trim()}");
            NoteFailed();
        }
        finally
        {
            sample?.Dispose();
            keep?.Dispose();
            if (!frameKept) frame.Dispose();
        }
    }

    /// <summary>The frame as an MF sample: its own texture (kept until output), an uploaded copy, or memory.</summary>
    private IMFSample? BuildSample(VideoFrame frame, out IDisposable? keep)
    {
        keep = null;
        if (_d3dAware)
        {
            ID3D11Texture2D texture;
            if (frame is D3D11Nv12Frame gpu && ReferenceEquals(gpu.Pool.D3D, _d3d))
            {
                texture = gpu.Texture;
                keep = frame;
            }
            else
            {
                _uploadPool ??= new Nv12TexturePool(_d3d!, Width, Height, UploadPoolCapacity);
                ID3D11Texture2D? uploaded;
                if (frame is Nv12Frame cpu)
                {
                    uploaded = _uploadPool.Upload(cpu.Data);
                }
                else
                {
                    var bytes = new byte[Width * Height * 3 / 2];
                    uploaded = frame.TryCopyNv12(bytes) ? _uploadPool.Upload(bytes) : null;
                }
                if (uploaded is null) return null;
                texture = uploaded;
                keep = new PoolLease(_uploadPool, uploaded);
            }
            using var buffer = MediaFactory.MFCreateDXGISurfaceBuffer(typeof(ID3D11Texture2D).GUID, texture, 0, false);
            var sample = MediaFactory.MFCreateSample();
            sample.AddBuffer(buffer);
            return sample;
        }
        var size = Width * Height * 3 / 2;
        using var memory = MediaFactory.MFCreateMemoryBuffer(size);
        memory.Lock(out var pointer, out _, out _);
        bool copied;
        try
        {
            copied = frame.TryCopyNv12(new Span<byte>((void*)pointer, size));
        }
        finally
        {
            memory.Unlock();
        }
        if (!copied) return null;
        memory.CurrentLength = size;
        var memorySample = MediaFactory.MFCreateSample();
        memorySample.AddBuffer(memory);
        return memorySample;
    }

    /// <summary>Everything a synchronous encoder has ready.</summary>
    private List<Ready>? Drain()
    {
        List<Ready>? ready = null;
        for (var guard = 0; guard < 16 && _transform is not null; guard++)
        {
            var (state, unit) = ProcessOutput();
            if (unit is not null) (ready ??= []).Add(unit);
            if (state is OutputState.NeedMoreInput or OutputState.Failed) break;
        }
        return ready;
    }

    private enum OutputState
    {
        Produced,
        NeedMoreInput,
        StreamChanged,
        Failed,
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct OutputDataBuffer
    {
        public uint StreamId;
        public nint Sample;
        public uint Status;
        public nint Events;
    }

    /// <summary>
    /// IMFTransform::ProcessOutput through the vtable, so the sample's references are ours to manage:
    /// a sample we supply stays ours; one the encoder supplies comes with a reference we release.
    /// </summary>
    private (OutputState State, Ready? Unit) ProcessOutput()
    {
        IMFSample? supplied = null;
        if (!_providesSamples)
        {
            supplied = MediaFactory.MFCreateSample();
            using var buffer = MediaFactory.MFCreateMemoryBuffer(_outputBufferSize);
            supplied.AddBuffer(buffer);
        }
        var data = new OutputDataBuffer { StreamId = 0, Sample = supplied?.NativePointer ?? 0 };
        uint status = 0;
        var transform = _transform!.NativePointer;
        var processOutput = (delegate* unmanaged[Stdcall]<nint, uint, uint, OutputDataBuffer*, uint*, int>)(*(nint**)transform)[ProcessOutputSlot];
        var hr = processOutput(transform, 0, 1, &data, &status);
        if (data.Events != 0) Marshal.Release(data.Events);
        var produced = supplied is null && data.Sample != 0 ? new IMFSample(data.Sample) : null;
        try
        {
            if (hr == TransformNeedMoreInput) return (OutputState.NeedMoreInput, null);
            if (hr == TransformStreamChange)
            {
                using (var type = _transform.GetOutputAvailableType(0, 0)) _transform.SetOutputType(0, type, 0);
                ReadSequenceHeader();
                ReadOutputStreamInfo();
                return (OutputState.StreamChanged, null);
            }
            if (hr < 0)
            {
                Log.Debug($"Encoder gagal mengeluarkan frame (0x{hr:X8}).");
                NoteFailed();
                return (OutputState.Failed, null);
            }
            var sample = supplied ?? produced;
            return (OutputState.Produced, sample is null ? null : TakeOutput(sample));
        }
        catch (SharpGenException e)
        {
            Log.Debug($"Encoder: {e.Message.Trim()}");
            NoteFailed();
            return (OutputState.Failed, null);
        }
        finally
        {
            produced?.Dispose();
            supplied?.Dispose();
        }
    }

    private Ready TakeOutput(IMFSample sample)
    {
        long time = 0;
        try
        {
            time = sample.SampleTime;
        }
        catch (SharpGenException)
        {
        }
        var ptsUs = (ulong)Math.Max(0, time / 10);
        var keyframe = sample.GetUInt32(SampleAttributeKeys.CleanPoint, out var clean).Success && clean != 0;
        byte[] bytes;
        using (var buffer = sample.ConvertToContiguousBuffer())
        {
            buffer.Lock(out var pointer, out _, out var length);
            try
            {
                bytes = new ReadOnlySpan<byte>((void*)pointer, length).ToArray();
            }
            finally
            {
                buffer.Unlock();
            }
        }
        // Every input up to this picture is done with: textures go back to their pools.
        ulong? submittedNs = null;
        while (_pending.TryPeek(out var pending) && pending.PtsUs <= ptsUs)
        {
            _pending.Dequeue();
            if (submittedNs is null || pending.PtsUs == ptsUs) submittedNs = pending.SubmittedNs;
            pending.Keep?.Dispose();
        }
        while (_pending.Count > MaxPending) _pending.Dequeue().Keep?.Dispose();
        return new Ready(AnnexB.NalUnits(bytes), keyframe ? true : null, ptsUs, submittedNs ?? MonotonicClock.NowNs);
    }

    private void DeliverAll(List<Ready>? ready)
    {
        if (ready is null) return;
        foreach (var unit in ready) Deliver(unit.Nals, unit.Keyframe, unit.PtsUs, unit.SubmittedNs);
    }

    /// <summary>An asynchronous encoder asks for input and announces output through events.</summary>
    private void EventLoop(IMFMediaEventGenerator events)
    {
        while (true)
        {
            IMFMediaEvent mediaEvent;
            try
            {
                mediaEvent = events.GetEvent(0);
            }
            catch (SharpGenException)
            {
                return; // shut down
            }
            List<Ready>? ready = null;
            using (mediaEvent)
            {
                switch (mediaEvent.EventType)
                {
                    case MediaEventTypes.TransformNeedInput:
                        lock (_mftGate)
                        {
                            if (_transform is null) break;
                            if (_held is { } held)
                            {
                                _held = null;
                                Submit(held.Frame, held.PtsUs, held.Forced);
                            }
                            else
                            {
                                _needInput++;
                            }
                        }
                        break;
                    case MediaEventTypes.TransformHaveOutput:
                        lock (_mftGate)
                        {
                            if (_transform is null) break;
                            var (_, unit) = ProcessOutput();
                            if (unit is not null) ready = [unit];
                        }
                        break;
                    case MediaEventTypes.Error:
                        Log.Warn($"Encoder GPU melapor error ({mediaEvent.Status.Description.Trim()}); dibuat ulang.");
                        NoteFailed();
                        _restart = true;
                        break;
                }
            }
            DeliverAll(ready);
        }
    }

    /// <summary>Gives an uploaded texture back to its pool.</summary>
    private sealed class PoolLease(Nv12TexturePool pool, ID3D11Texture2D texture) : IDisposable
    {
        private int _returned;

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _returned, 1) == 0) pool.Return(texture);
        }
    }
}
