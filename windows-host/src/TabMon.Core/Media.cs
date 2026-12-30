namespace TabMon.Core;

/// <summary>Which of the tablet's cameras to stream.</summary>
public enum CameraFacing : byte
{
    Front = 0,
    Back = 1,
}

/// <summary>The tablet's camera as it reports it (cameraStatus).</summary>
public enum CameraState : byte
{
    Off = 0,
    Active = 1,
    Denied = 2,
    Unavailable = 3,
}

/// <summary>The tablet's microphone as it reports it (micStatus).</summary>
public enum MicState : byte
{
    Off = 0,
    Active = 1,
    Denied = 2,
    Unavailable = 3,
}

public static class MediaEnums
{
    public static CameraFacing ToCameraFacing(byte raw) => raw == 1 ? CameraFacing.Back : CameraFacing.Front;
    public static CameraState ToCameraState(byte raw) => raw <= 3 ? (CameraState)raw : CameraState.Unavailable;
    public static MicState ToMicState(byte raw) => raw <= 3 ? (MicState)raw : MicState.Unavailable;
}

/// <summary>Host → tablet (cameraRequest): 7 bytes.</summary>
public sealed record CameraRequestPayload(bool Enabled, CameraFacing Facing = CameraFacing.Front, ushort ShortSide = 720, byte Fps = 30, ushort BitrateKbps = 2_500)
{
    public const int Size = 7;

    public byte[] Encode() => new ByteWriter(Size)
        .U8(Enabled ? (byte)1 : (byte)0).U8((byte)Facing).U16(ShortSide).U8(Fps).U16(BitrateKbps).ToArray();

    public static CameraRequestPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var raw = r.U8();
        if (raw > 1) throw ProtocolException.Invalid($"cameraRequest={raw}");
        return new CameraRequestPayload(raw == 1, MediaEnums.ToCameraFacing(r.U8()), r.U16(), r.U8(), r.U16());
    }
}

/// <summary>Tablet → host (cameraFrame): flags, presentation time, then one Annex-B access unit.</summary>
public sealed record CameraFramePayload(byte Flags, ulong PtsUs, byte[] AnnexB)
{
    public const int HeaderSize = 9;
    public const int MaxSize = 1 << 20;
    public const byte FlagKeyframe = 1 << 0;

    public bool IsKeyframe => (Flags & FlagKeyframe) != 0;

    public byte[] Encode() => new ByteWriter(HeaderSize + AnnexB.Length).U8(Flags).U64(PtsUs).Bytes(AnnexB).ToArray();

    public static CameraFramePayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var flags = r.U8();
        var pts = r.U64();
        return new CameraFramePayload(flags, pts, r.Rest());
    }
}

/// <summary>Tablet → host (cameraStatus): 7 bytes.</summary>
public sealed record CameraStatusPayload
{
    public const int Size = 7;

    public CameraStatusPayload(CameraState state, CameraFacing facing = CameraFacing.Front, ushort width = 0, ushort height = 0, int rotationDegrees = 0)
    {
        State = state;
        Facing = facing;
        Width = width;
        Height = height;
        RotationDegrees = ((rotationDegrees % 360) + 360) % 360 / 90 * 90;
    }

    public CameraState State { get; }
    public CameraFacing Facing { get; }
    public ushort Width { get; }
    public ushort Height { get; }
    /// <summary>Clockwise turn (0, 90, 180, 270) that shows the picture upright.</summary>
    public int RotationDegrees { get; }

    public byte[] Encode() => new ByteWriter(Size)
        .U8((byte)State).U8((byte)Facing).U16(Width).U16(Height).U8((byte)(RotationDegrees / 90)).ToArray();

    public static CameraStatusPayload Decode(ReadOnlySpan<byte> data)
    {
        var r = new ByteReader(data);
        var state = MediaEnums.ToCameraState(r.U8());
        if (r.Remaining < 6) return new CameraStatusPayload(state);
        return new CameraStatusPayload(state, MediaEnums.ToCameraFacing(r.U8()), r.U16(), r.U16(), (r.U8() & 3) * 90);
    }
}
