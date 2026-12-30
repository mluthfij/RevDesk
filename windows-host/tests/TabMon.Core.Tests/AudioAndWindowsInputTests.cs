using TabMon.Core;

namespace TabMon.Core.Tests;

public sealed class AudioAndWindowsInputTests
{
    [Fact]
    public void StereoImaAdpcmRoundTripsAndSkipsExactSilence()
    {
        var encoder = new ImaAdpcmEncoder();
        var silence = new short[AudioConstants.SamplesPerPacket * 2];
        Assert.Null(encoder.EncodePacketIfNonSilent(0, silence));

        var pcm = new short[AudioConstants.SamplesPerPacket * 2];
        for (var i = 0; i < AudioConstants.SamplesPerPacket; i++)
        {
            pcm[i * 2] = (short)(Math.Sin(2 * Math.PI * 440 * i / AudioConstants.SampleRate) * 16_000);
            pcm[i * 2 + 1] = (short)(Math.Cos(2 * Math.PI * 660 * i / AudioConstants.SampleRate) * 12_000);
        }

        var packet = encoder.EncodePacketIfNonSilent(7, pcm);
        Assert.NotNull(packet);
        Assert.Equal(AudioConstants.FrameByteSize(AudioConstants.SamplesPerPacket), packet!.Length);

        var wrapped = ImaAdpcmCodec.WrapUdp(packet, 0x0102030405060708UL);
        Assert.True(wrapped.Length <= ProtocolConstants.MaxUdpDatagram);
        Assert.Null(ImaAdpcmCodec.UnwrapUdp(wrapped, 99));
        var unwrapped = ImaAdpcmCodec.UnwrapUdp(wrapped, 0x0102030405060708UL);
        Assert.NotNull(unwrapped);

        var decoded = ImaAdpcmCodec.DecodeFrame(unwrapped!);
        Assert.Equal(7u, decoded.Header.Seq);
        Assert.Equal(AudioConstants.SampleRate, decoded.Header.SampleRate);
        Assert.Equal(AudioConstants.Channels, decoded.Header.Channels);
        Assert.Equal(pcm.Length, decoded.Samples.Length);
        var sumSqErr = 0.0;
        var sumSqSig = 0.0;
        for (var i = 0; i < pcm.Length; i++)
        {
            double e = decoded.Samples[i] - pcm[i];
            sumSqErr += e * e;
            sumSqSig += pcm[i] * (double)pcm[i];
        }
        Assert.True(sumSqErr / sumSqSig < 0.02, $"ADPCM distortion too high: {sumSqErr / sumSqSig}");
    }

    [Fact]
    public void MicFrameCodecRoundTripsAndValidatesHeader()
    {
        var encoder = new MicFrameCodec.Encoder();
        var pcm = new short[MicFrameCodec.SamplesPerFrame];
        for (var i = 0; i < pcm.Length; i++)
        {
            pcm[i] = (short)(Math.Sin(2 * Math.PI * 500 * i / MicFrameCodec.SampleRate) * 14_000);
        }
        var frame = encoder.Encode(42, pcm);
        Assert.NotNull(frame);
        Assert.Equal(MicFrameCodec.FrameByteSize(pcm.Length), frame!.Length);

        var decoded = MicFrameCodec.Decode(frame);
        Assert.Equal(42u, decoded.Seq);
        Assert.Equal(pcm.Length, decoded.Samples.Length);

        var badRate = (byte[])frame.Clone();
        badRate[4] = 0xBB;
        badRate[5] = 0x80; // 48000 instead of 16000
        Assert.Throws<ProtocolException>(() => MicFrameCodec.Decode(badRate));
    }

    [Fact]
    public void WindowsHostFeatureBitDoesNotCollideWithExistingBits()
    {
        var payload = new InputFeaturesPayload(HostInputFeatures.SwipeTracking | HostInputFeatures.HardwareKeyboard | HostInputFeatures.MouseRelative | HostInputFeatures.VideoAck | HostInputFeatures.WindowsHost);
        var decoded = InputFeaturesPayload.Decode(payload.Encode());
        Assert.True(decoded.Features.HasFlag(HostInputFeatures.WindowsHost));
        Assert.Equal((byte)0x1F, (byte)decoded.Features);
    }

    [Fact]
    public void WindowsKeyMapTranslatesCoreKeysAndWindowsSwipes()
    {
        Assert.Equal(new WindowsKey(0x41), WindowsKeyMap.FromMacKeyCode(0));   // A
        Assert.Equal(new WindowsKey(0x43), WindowsKeyMap.FromMacKeyCode(8));   // C
        Assert.Equal(new WindowsKey(0x5B, true), WindowsKeyMap.FromMacKeyCode(55)); // Left Cmd -> LWin
        Assert.Equal(new WindowsKey(0xA2), WindowsKeyMap.FromMacKeyCode(59));  // Left Ctrl
        Assert.Equal(new WindowsKey(0xA4), WindowsKeyMap.FromMacKeyCode(58));  // Left Opt -> LAlt
        Assert.Equal(new WindowsKey(0xA5, true), WindowsKeyMap.FromMacKeyCode(61)); // Right Opt -> RAlt
        Assert.Equal(new WindowsKey(0x26, true), WindowsKeyMap.FromMacKeyCode(126)); // Up arrow
        Assert.Equal(new WindowsKey(0x2E, true), WindowsKeyMap.FromMacKeyCode(117)); // Forward delete
        Assert.Equal(new WindowsKey(0x7B), WindowsKeyMap.FromMacKeyCode(111)); // F12
        Assert.Equal(new WindowsKey(WindowsKeyMap.VkReturn), WindowsKeyMap.FromSpecialKey(SpecialKey.Return));
        Assert.Equal(new WindowsKey(WindowsKeyMap.VkBack), WindowsKeyMap.FromSpecialKey(SpecialKey.Backspace));
        Assert.Equal(new WindowsKey(WindowsKeyMap.VkTab), WindowsKeyMap.FromSpecialKey(SpecialKey.Tab));
        Assert.Equal(new WindowsKey(WindowsKeyMap.VkEscape), WindowsKeyMap.FromSpecialKey(SpecialKey.Escape));

        var up = WindowsKeyMap.SwipeShortcut(SwipeDirection.Up);
        Assert.Equal([new WindowsKey(WindowsKeyMap.VkLWin, true), new WindowsKey(WindowsKeyMap.VkTab)], up.Keys);
        var down = WindowsKeyMap.SwipeShortcut(SwipeDirection.Down);
        Assert.Equal([new WindowsKey(WindowsKeyMap.VkLWin, true), new WindowsKey(WindowsKeyMap.VkD)], down.Keys);
        var left = WindowsKeyMap.SwipeShortcut(SwipeDirection.Left);
        Assert.Equal([new WindowsKey(WindowsKeyMap.VkLControl), new WindowsKey(WindowsKeyMap.VkLWin, true), new WindowsKey(WindowsKeyMap.VkRight, true)], left.Keys);
        var right = WindowsKeyMap.SwipeShortcut(SwipeDirection.Right);
        Assert.Equal([new WindowsKey(WindowsKeyMap.VkLControl), new WindowsKey(WindowsKeyMap.VkLWin, true), new WindowsKey(WindowsKeyMap.VkLeft, true)], right.Keys);
    }

    [Fact]
    public void SwipeTrackingDecisionsMatchGestureThresholds()
    {
        var upProgress = SwipeTracking.Progress(SwipeAxis.Vertical, -25_000);
        Assert.True(upProgress > 0.3);
        Assert.True(SwipeTracking.ShouldComplete(upProgress, 0));
        Assert.Equal(SwipeDirection.Up, SwipeTracking.Direction(SwipeAxis.Vertical, upProgress));
        Assert.False(SwipeTracking.ShouldComplete(upProgress, SwipeTracking.Speed(SwipeAxis.Vertical, 40_000))); // flicked back

        var shortFlickLeft = SwipeTracking.Progress(SwipeAxis.Horizontal, -6_000);
        Assert.True(SwipeTracking.ShouldComplete(shortFlickLeft, SwipeTracking.Speed(SwipeAxis.Horizontal, -50_000)));
        Assert.Equal(SwipeDirection.Left, SwipeTracking.Direction(SwipeAxis.Horizontal, shortFlickLeft));

        Assert.False(SwipeTracking.ShouldComplete(SwipeTracking.Progress(SwipeAxis.Horizontal, 500), 1.0));
    }

    [Fact]
    public void WheelAccumulatorPreservesNaturalDirectionAndSubNotchDeltas()
    {
        var acc = new WheelAccumulator();
        // Drag fingers down (+dy) -> content moves down -> Win32 wheel positive (scroll up).
        var (v1, h1) = acc.Add(0, 655, 1920, 1080, pixelsPerNotch: 96); // ~10.8 px
        Assert.True(v1 > 0);
        Assert.Equal(0, h1);

        // Drag fingers right (+dx) -> content moves right -> Win32 hwheel negative (scroll left).
        var (_, h2) = acc.Add(1000, 0, 1920, 1080, pixelsPerNotch: 96);
        Assert.True(h2 < 0);

        // Very small moves accumulate instead of vanishing.
        acc.Reset();
        var sum = 0;
        for (var i = 0; i < 20; i++) sum += acc.Add(0, 10, 1920, 1080, pixelsPerNotch: 96).WheelV;
        Assert.True(sum > 0);

        Assert.Equal((240, -120), WheelAccumulator.Raw(2, -1));
    }

    [Fact]
    public void VirtualDesktopCoordsHandleNegativeOriginsAndClamping()
    {
        // Primary 1920x1080 at (0,0), secondary 1280x800 to the left at (-1280, 0).
        Assert.Equal((0, 0), VirtualDesktopCoords.ToAbsolute(-1280, 0, -1280, 0, 3200, 1080));
        Assert.Equal((65_535, 65_535), VirtualDesktopCoords.ToAbsolute(1919, 1079, -1280, 0, 3200, 1080));
        Assert.Equal((0, 0), VirtualDesktopCoords.ToAbsolute(-9999, -9999, -1280, 0, 3200, 1080));
        Assert.Equal((65_535, 65_535), VirtualDesktopCoords.ToAbsolute(9999, 9999, -1280, 0, 3200, 1080));
        var (mx, _) = VirtualDesktopCoords.ToAbsolute(0, 540, -1280, 0, 3200, 1080);
        Assert.InRange(mx, 26_100, 26_300); // 1280 / 3199 * 65535 ~= 26222
    }
}
