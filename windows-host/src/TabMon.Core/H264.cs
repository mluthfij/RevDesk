namespace TabMon.Core;

public sealed class H264BitstreamException(string message) : Exception(message);

/// <summary>Reads bits MSB-first from an RBSP (emulation prevention already removed).</summary>
public sealed class BitReader(byte[] bytes)
{
    private int _bitPosition;

    public int BitsRemaining => bytes.Length * 8 - _bitPosition;

    public uint U(int count)
    {
        if (count is < 0 or > 32) throw new ArgumentOutOfRangeException(nameof(count));
        if (BitsRemaining < count) throw new H264BitstreamException("end of data");
        uint value = 0;
        for (var i = 0; i < count; i++)
        {
            var b = bytes[_bitPosition >> 3];
            var bit = (b >> (7 - (_bitPosition & 7))) & 1;
            value = (value << 1) | (uint)bit;
            _bitPosition++;
        }
        return value;
    }

    /// <summary>Unsigned Exp-Golomb, limited to 32-bit values.</summary>
    public uint Ue()
    {
        var leadingZeros = 0;
        while (U(1) == 0)
        {
            leadingZeros++;
            if (leadingZeros > 31) throw new H264BitstreamException("invalid code");
        }
        if (leadingZeros == 0) return 0;
        ulong suffix = U(leadingZeros);
        return (uint)((1UL << leadingZeros) - 1 + suffix);
    }

    public int Se()
    {
        long code = Ue();
        return (int)((code & 1) == 1 ? (code + 1) / 2 : -(code / 2));
    }
}

/// <summary>Writes bits MSB-first; Bytes is the RBSP (add emulation prevention before shipping).</summary>
public sealed class BitWriter
{
    private readonly List<byte> _bytes = [];
    private byte _current;
    private int _filled;

    public byte[] Bytes => [.. _bytes];

    public void U(int count, uint value)
    {
        if (count is < 0 or > 32) throw new ArgumentOutOfRangeException(nameof(count));
        for (var shift = count - 1; shift >= 0; shift--)
        {
            _current = (byte)((_current << 1) | (int)((value >> shift) & 1));
            _filled++;
            if (_filled == 8)
            {
                _bytes.Add(_current);
                _current = 0;
                _filled = 0;
            }
        }
    }

    public void Ue(uint value)
    {
        var codeNum = (ulong)value + 1;
        var bitLength = 64 - System.Numerics.BitOperations.LeadingZeroCount(codeNum);
        U(bitLength - 1, 0);
        if (bitLength > 32)
        {
            U(bitLength - 32, (uint)(codeNum >> 32));
            U(32, unchecked((uint)codeNum));
        }
        else
        {
            U(bitLength, (uint)codeNum);
        }
    }

    public void Se(int value)
    {
        var mapped = value > 0 ? (uint)(2 * (long)value - 1) : (uint)(-2 * (long)value);
        Ue(mapped);
    }

    /// <summary>rbsp_trailing_bits(): a stop bit then zero padding to the byte boundary.</summary>
    public void TrailingBits()
    {
        U(1, 1);
        while (_filled != 0) U(1, 0);
    }
}

public static class H264Bitstream
{
    /// <summary>EBSP → RBSP: drops the 0x03 inserted after every 00 00.</summary>
    public static byte[] RemoveEmulationPrevention(ReadOnlySpan<byte> ebsp)
    {
        var output = new List<byte>(ebsp.Length);
        var zeros = 0;
        foreach (var b in ebsp)
        {
            if (zeros >= 2 && b == 0x03)
            {
                zeros = 0;
                continue;
            }
            output.Add(b);
            zeros = b == 0 ? zeros + 1 : 0;
        }
        return [.. output];
    }

    /// <summary>RBSP → EBSP: inserts 0x03 wherever 00 00 would be followed by a byte ≤ 0x03.</summary>
    public static byte[] AddEmulationPrevention(ReadOnlySpan<byte> rbsp)
    {
        var output = new List<byte>(rbsp.Length + rbsp.Length / 64 + 1);
        var zeros = 0;
        foreach (var b in rbsp)
        {
            if (zeros >= 2 && b <= 0x03)
            {
                output.Add(0x03);
                zeros = 0;
            }
            output.Add(b);
            zeros = b == 0 ? zeros + 1 : 0;
        }
        return [.. output];
    }
}

/// <summary>
/// Rewrites an H.264 SPS so its VUI declares max_num_reorder_frames = 0 and the smallest legal
/// max_dec_frame_buffering. Without that hint many Android hardware decoders hold several decoded
/// frames before outputting them, which adds 1–16 frames of latency even though the stream has no
/// B-frames. Every other field is copied bit-for-bit.
/// </summary>
public static class H264SpsRewriter
{
    public sealed record BitstreamRestriction(
        bool MotionVectorsOverPicBoundaries, uint MaxBytesPerPicDenom, uint MaxBitsPerMbDenom,
        uint Log2MaxMvLengthHorizontal, uint Log2MaxMvLengthVertical, uint MaxNumReorderFrames, uint MaxDecFrameBuffering);

    public sealed record TimingInfo(uint NumUnitsInTick, uint TimeScale);

    public sealed record Info(
        uint ProfileIdc, uint LevelIdc, int Width, int Height, uint MaxNumRefFrames, bool HasVui,
        TimingInfo? Timing, uint? ColourMatrix, BitstreamRestriction? Restriction);

    private static readonly HashSet<uint> HighProfiles = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135];

    public static Info? Parse(ReadOnlySpan<byte> sps)
    {
        try
        {
            return Walk(sps, rewrite: false).Info;
        }
        catch (H264BitstreamException)
        {
            return null;
        }
    }

    /// <summary>Null when the SPS uses features we do not rewrite (scaling matrices) or is malformed.</summary>
    public static byte[]? WithLowLatencyVui(ReadOnlySpan<byte> sps)
    {
        try
        {
            var result = Walk(sps, rewrite: true);
            if (result.Rbsp is null) return null;
            var ebsp = H264Bitstream.AddEmulationPrevention(result.Rbsp);
            var output = new byte[1 + ebsp.Length];
            output[0] = sps[0];
            ebsp.CopyTo(output, 1);
            return output;
        }
        catch (H264BitstreamException)
        {
            return null;
        }
    }

    private static (Info Info, byte[]? Rbsp) Walk(ReadOnlySpan<byte> sps, bool rewrite)
    {
        if (sps.Length <= 4 || (sps[0] & 0x1F) != AnnexB.NalSps) throw new H264BitstreamException("not an SPS");
        var r = new BitReader(H264Bitstream.RemoveEmulationPrevention(sps[1..]));
        var w = new BitWriter();

        uint Cu(int n)
        {
            var v = r.U(n);
            if (rewrite) w.U(n, v);
            return v;
        }
        uint Cue()
        {
            var v = r.Ue();
            if (rewrite) w.Ue(v);
            return v;
        }
        void Cse()
        {
            var v = r.Se();
            if (rewrite) w.Se(v);
        }
        void HrdParameters()
        {
            var cpbCount = Cue();
            if (cpbCount > 31) throw new H264BitstreamException("invalid code");
            Cu(4);
            Cu(4);
            for (var i = 0; i <= cpbCount; i++)
            {
                Cue();
                Cue();
                Cu(1);
            }
            Cu(5);
            Cu(5);
            Cu(5);
            Cu(5);
        }

        var profile = Cu(8);
        Cu(8); // constraint_set flags + reserved_zero_2bits
        var level = Cu(8);
        if (Cue() > 31) throw new H264BitstreamException("invalid code"); // seq_parameter_set_id

        uint chromaFormatIdc = 1;
        var separateColourPlane = false;
        if (HighProfiles.Contains(profile))
        {
            chromaFormatIdc = Cue();
            if (chromaFormatIdc > 3) throw new H264BitstreamException("invalid code");
            if (chromaFormatIdc == 3) separateColourPlane = Cu(1) == 1;
            Cue(); // bit_depth_luma_minus8
            Cue(); // bit_depth_chroma_minus8
            Cu(1); // qpprime_y_zero_transform_bypass_flag
            if (Cu(1) == 1) throw new H264BitstreamException("seq_scaling_matrix_present_flag");
        }

        Cue(); // log2_max_frame_num_minus4
        var pocType = Cue();
        switch (pocType)
        {
            case 0:
                Cue();
                break;
            case 1:
                Cu(1);
                Cse();
                Cse();
                var cycle = Cue();
                if (cycle > 255) throw new H264BitstreamException("invalid code");
                for (var i = 0; i < cycle; i++) Cse();
                break;
            case 2:
                break;
            default:
                throw new H264BitstreamException("invalid code");
        }

        var maxNumRefFrames = Cue();
        Cu(1); // gaps_in_frame_num_value_allowed_flag
        var widthInMbs = Cue() + 1;
        var heightInMapUnits = Cue() + 1;
        var frameMbsOnly = Cu(1);
        if (frameMbsOnly == 0) Cu(1); // mb_adaptive_frame_field_flag
        Cu(1); // direct_8x8_inference_flag

        uint cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0;
        if (Cu(1) == 1)
        {
            cropLeft = Cue();
            cropRight = Cue();
            cropTop = Cue();
            cropBottom = Cue();
        }

        var chromaArrayType = separateColourPlane ? 0 : chromaFormatIdc;
        var subWidthC = chromaFormatIdc == 3 ? 1u : 2u;
        var subHeightC = chromaFormatIdc == 1 ? 2u : 1u;
        var cropUnitX = chromaArrayType == 0 ? 1u : subWidthC;
        var cropUnitY = (chromaArrayType == 0 ? 1u : subHeightC) * (2 - frameMbsOnly);
        var fullWidth = (long)widthInMbs * 16;
        var fullHeight = (long)(2 - frameMbsOnly) * heightInMapUnits * 16;
        var width = fullWidth - (long)cropUnitX * (cropLeft + cropRight);
        var height = fullHeight - (long)cropUnitY * (cropTop + cropBottom);
        if (width <= 0 || height <= 0) throw new H264BitstreamException("invalid code");

        TimingInfo? timing = null;
        uint? colourMatrix = null;
        BitstreamRestriction? restriction = null;

        var vuiPresent = r.U(1) == 1;
        if (rewrite) w.U(1, 1); // the rewritten SPS always carries a VUI

        if (vuiPresent)
        {
            if (Cu(1) == 1 && Cu(8) == 255) // aspect_ratio_info_present_flag / aspect_ratio_idc
            {
                Cu(16);
                Cu(16);
            }
            if (Cu(1) == 1) Cu(1); // overscan
            if (Cu(1) == 1) // video_signal_type_present_flag
            {
                Cu(3);
                Cu(1);
                if (Cu(1) == 1)
                {
                    Cu(8);
                    Cu(8);
                    colourMatrix = Cu(8);
                }
            }
            if (Cu(1) == 1) // chroma_loc_info_present_flag
            {
                Cue();
                Cue();
            }
            if (Cu(1) == 1) // timing_info_present_flag
            {
                var units = Cu(32);
                var scale = Cu(32);
                Cu(1);
                timing = new TimingInfo(units, scale);
            }
            var nalHrd = Cu(1) == 1;
            if (nalHrd) HrdParameters();
            var vclHrd = Cu(1) == 1;
            if (vclHrd) HrdParameters();
            if (nalHrd || vclHrd) Cu(1); // low_delay_hrd_flag
            Cu(1); // pic_struct_present_flag
            if (r.U(1) == 1) // bitstream_restriction_flag (re-emitted below)
            {
                restriction = new BitstreamRestriction(
                    r.U(1) == 1, r.Ue(), r.Ue(), r.Ue(), r.Ue(), r.Ue(), r.Ue());
            }
        }
        else if (rewrite)
        {
            // aspect, overscan, video signal, chroma loc, timing, nal hrd, vcl hrd, pic_struct: all absent.
            w.U(8, 0);
        }

        var info = new Info(profile, level, (int)width, (int)height, maxNumRefFrames, vuiPresent, timing, colourMatrix, restriction);
        if (!rewrite) return (info, null);

        w.U(1, 1); // bitstream_restriction_flag
        w.U(1, (restriction?.MotionVectorsOverPicBoundaries ?? true) ? 1u : 0u);
        w.Ue(restriction?.MaxBytesPerPicDenom ?? 2);
        w.Ue(restriction?.MaxBitsPerMbDenom ?? 1);
        w.Ue(restriction?.Log2MaxMvLengthHorizontal ?? 16);
        w.Ue(restriction?.Log2MaxMvLengthVertical ?? 16);
        w.Ue(0); // max_num_reorder_frames: no B-frames, output every frame immediately
        w.Ue(Math.Max(1, maxNumRefFrames)); // max_dec_frame_buffering (must be ≥ max_num_ref_frames)
        w.TrailingBits();
        return (info, w.Bytes);
    }
}

/// <summary>Annex-B helpers: split encoder output into NAL units and rebuild what goes on the wire.</summary>
public static class AnnexB
{
    public static ReadOnlySpan<byte> StartCode => [0, 0, 0, 1];

    public const byte NalSlice = 1;
    public const byte NalIdr = 5;
    public const byte NalSei = 6;
    public const byte NalSps = 7;
    public const byte NalPps = 8;
    public const byte NalAccessUnitDelimiter = 9;

    public static byte NalType(ReadOnlySpan<byte> nal) => nal.IsEmpty ? (byte)0 : (byte)(nal[0] & 0x1F);

    /// <summary>Splits an Annex-B stream on 3- or 4-byte start codes (payload ranges, no copies).</summary>
    public static List<Range> NalUnitRanges(ReadOnlySpan<byte> data)
    {
        var starts = new List<(int CodeStart, int PayloadStart)>();
        var i = 0;
        while (i + 2 < data.Length)
        {
            if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1)
            {
                var codeStart = i > 0 && data[i - 1] == 0 ? i - 1 : i;
                starts.Add((codeStart, i + 3));
                i += 3;
            }
            else
            {
                i++;
            }
        }
        var units = new List<Range>(starts.Count);
        for (var n = 0; n < starts.Count; n++)
        {
            var end = n + 1 < starts.Count ? starts[n + 1].CodeStart : data.Length;
            if (end > starts[n].PayloadStart) units.Add(new Range(starts[n].PayloadStart, end));
        }
        return units;
    }

    public static List<byte[]> NalUnits(ReadOnlySpan<byte> data)
    {
        var result = new List<byte[]>();
        foreach (var range in NalUnitRanges(data)) result.Add(data[range].ToArray());
        return result;
    }

    /// <summary>Splits AVCC (length-prefixed) sample data. Null when a length prefix is invalid.</summary>
    public static List<byte[]>? NalUnitsFromAvcc(ReadOnlySpan<byte> data, int nalLengthSize)
    {
        if (nalLengthSize is not (1 or 2 or 4)) return null;
        var units = new List<byte[]>();
        var index = 0;
        while (index < data.Length)
        {
            if (data.Length - index < nalLengthSize) return null;
            var length = 0;
            for (var o = 0; o < nalLengthSize; o++) length = (length << 8) | data[index + o];
            index += nalLengthSize;
            if (length <= 0 || data.Length - index < length) return null;
            units.Add(data.Slice(index, length).ToArray());
            index += length;
        }
        return units;
    }

    /// <summary>
    /// The access unit as the tablet wants it: 4-byte start codes, SEI and access-unit delimiters
    /// dropped, parameter sets only in front of a keyframe (so every keyframe is self-contained).
    /// </summary>
    public static byte[] BuildAccessUnit(IReadOnlyList<byte[]> slices, (byte[] Sps, byte[] Pps)? prependParameterSets)
    {
        var size = slices.Sum(s => s.Length + 4) + (prependParameterSets is { } ps ? ps.Sps.Length + ps.Pps.Length + 8 : 0);
        var output = new byte[size];
        var offset = 0;
        void Append(byte[] nal)
        {
            StartCode.CopyTo(output.AsSpan(offset));
            nal.CopyTo(output, offset + 4);
            offset += 4 + nal.Length;
        }
        if (prependParameterSets is { } sets)
        {
            Append(sets.Sps);
            Append(sets.Pps);
        }
        foreach (var slice in slices) Append(slice);
        return output;
    }
}

/// <summary>
/// Turns raw encoder output (Annex-B or AVCC, parameter sets in-band or out of band) into what goes
/// on the wire: rewritten SPS, VIDEO_CONFIG when the parameter sets change, self-contained keyframes.
/// Not thread-safe: one per encoder, called from the encoder's output thread.
/// </summary>
public sealed class AccessUnitAssembler
{
    private (byte[] Original, byte[] Rewritten)? _cachedSps;

    public (byte[] Sps, byte[] Pps)? ParameterSets { get; private set; }

    /// <summary>Raised with the (rewritten) SPS and the PPS whenever they change.</summary>
    public event Action<byte[], byte[]>? ParameterSetsChanged;

    /// <summary>A warning for the log when an SPS cannot be rewritten (decoder may then hold frames).</summary>
    public event Action<string>? Warning;

    /// <summary>Feed out-of-band parameter sets (e.g. from an avcC record or MF_MT_MPEG_SEQUENCE_HEADER).</summary>
    public void SetParameterSets(byte[] sps, byte[] pps) => Update(sps, pps);

    /// <summary>
    /// Returns the wire access unit and whether it is a keyframe, or null when nothing decodable is left
    /// (e.g. a lone parameter-set packet).
    /// </summary>
    public (byte[] Data, bool IsKeyframe)? Assemble(IReadOnlyList<byte[]> nals, bool? keyframeHint = null)
    {
        byte[]? sps = null, pps = null;
        var slices = new List<byte[]>(nals.Count);
        var hasIdr = false;
        foreach (var nal in nals)
        {
            switch (AnnexB.NalType(nal))
            {
                case AnnexB.NalSps:
                    sps = nal;
                    break;
                case AnnexB.NalPps:
                    pps = nal;
                    break;
                case AnnexB.NalSei:
                case AnnexB.NalAccessUnitDelimiter:
                    break;
                case 0:
                    break;
                default:
                    if (AnnexB.NalType(nal) == AnnexB.NalIdr) hasIdr = true;
                    slices.Add(nal);
                    break;
            }
        }
        if (sps is not null && pps is not null) Update(sps, pps);
        else if (sps is not null && ParameterSets is { } current) Update(sps, current.Pps);
        else if (pps is not null && ParameterSets is { } current2) Update(current2.Sps, pps, spsIsRewritten: true);
        if (slices.Count == 0) return null;
        var isKeyframe = hasIdr || keyframeHint == true;
        var prepend = isKeyframe ? ParameterSets : null;
        return (AnnexB.BuildAccessUnit(slices, prepend), isKeyframe);
    }

    private void Update(byte[] sps, byte[] pps, bool spsIsRewritten = false)
    {
        byte[] rewritten;
        if (spsIsRewritten)
        {
            rewritten = sps;
        }
        else if (_cachedSps is { } cached && cached.Original.AsSpan().SequenceEqual(sps))
        {
            rewritten = cached.Rewritten;
        }
        else
        {
            var patched = H264SpsRewriter.WithLowLatencyVui(sps);
            if (patched is null) Warning?.Invoke("SPS tidak bisa di-rewrite; memakai SPS asli (decoder mungkin menahan frame).");
            rewritten = patched ?? sps;
            _cachedSps = (sps, rewritten);
        }
        var changed = ParameterSets is not { } old || !old.Sps.AsSpan().SequenceEqual(rewritten) || !old.Pps.AsSpan().SequenceEqual(pps);
        ParameterSets = (rewritten, pps);
        if (changed) ParameterSetsChanged?.Invoke(rewritten, pps);
    }
}
