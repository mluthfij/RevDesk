using TabMon.Core;

namespace TabMon.Core.Tests;

public sealed class FramingTests
{
    [Fact]
    public void AdvertisesRevDeskService() => Assert.Equal("_revdesk._tcp", ProtocolConstants.ServiceType);

    [Fact]
    public void RoundTripAndBytesConsumed()
    {
        var a = new ControlFrame(ControlMessageType.Ping, new PingPayload(42).Encode()).Encode();
        var b = new ControlFrame(ControlMessageType.Disconnect).Encode();
        byte[] both = [.. a, .. b];
        var first = ControlFrame.Decode(both);
        Assert.NotNull(first);
        Assert.Equal(ControlMessageType.Ping, first.Value.Frame.Type);
        Assert.Equal(a.Length, first.Value.BytesConsumed);
        var second = ControlFrame.Decode(both.AsSpan(first.Value.BytesConsumed));
        Assert.Equal(ControlMessageType.Disconnect, second!.Value.Frame.Type);
    }

    [Fact]
    public void PartialBufferReturnsNullAndGarbageThrowsEarly()
    {
        var frame = new ControlFrame(ControlMessageType.Ping, new PingPayload(1).Encode()).Encode();
        Assert.Null(ControlFrame.Decode(frame.AsSpan(0, 5)));
        Assert.Null(ControlFrame.Decode(frame.AsSpan(0, frame.Length - 1)));
        var ex = Assert.Throws<ProtocolException>(() => ControlFrame.Decode([0x54, 0x00]));
        Assert.Equal(ProtocolErrorKind.InvalidMagic, ex.Kind);
    }

    [Fact]
    public void WrongVersionUnknownTypeAndHugeLengthThrow()
    {
        Assert.Equal(ProtocolErrorKind.UnsupportedVersion,
            Assert.Throws<ProtocolException>(() => ControlFrame.Decode([0x54, 0x4D, 0x02, 0x09, 0, 0, 0, 0])).Kind);
        Assert.Equal(ProtocolErrorKind.UnknownMessageType,
            Assert.Throws<ProtocolException>(() => ControlFrame.Decode([0x54, 0x4D, 0x01, 0x7F, 0, 0, 0, 0])).Kind);
        Assert.Equal(ProtocolErrorKind.PayloadTooLarge,
            Assert.Throws<ProtocolException>(() => ControlFrame.Decode([0x54, 0x4D, 0x01, 0x09, 0x00, 0x01, 0x00, 0x01])).Kind);
        // Video may exceed the control limit, but is still bounded.
        Assert.Null(ControlFrame.Decode([0x54, 0x4D, 0x01, 0x0B, 0x00, 0x02, 0x00, 0x00]));
        Assert.Throws<ProtocolException>(() => ControlFrame.Decode([0x54, 0x4D, 0x01, 0x0B, 0x7F, 0x00, 0x00, 0x00]));
    }

    [Fact]
    public void HelloDecodesEveryLayout()
    {
        var full = HelloPayload.Decode(GoldenVectorsTests.Vector("hello_full"));
        Assert.Equal(50_123, full.UdpPort);
        Assert.Equal(TransportMode.Udp, full.Transport);
        Assert.True(full.Capabilities.HasFlag(ClientCapabilities.Pairing));
        Assert.Equal(ClientCapabilitiesExt.Camera | ClientCapabilitiesExt.RemoteAccess | ClientCapabilitiesExt.Clipboard, full.CapabilitiesExt);
        var identity = HelloIdentity.Decode(GoldenVectorsTests.Vector("hello_full"));
        Assert.NotNull(identity);
        Assert.Equal("Tab Uji ✓", identity.Name);

        var old = HelloPayload.Decode(GoldenVectorsTests.Vector("hello_v1_tcp_no_caps"));
        Assert.Equal(ClientCapabilities.None, old.Capabilities);
        Assert.Equal(TransportMode.Tcp, old.Transport);
        Assert.Null(HelloIdentity.Decode(GoldenVectorsTests.Vector("hello_v1_tcp_no_caps")));

        Assert.Throws<ProtocolException>(() => HelloPayload.Decode([0, 0, 5, 0, 3, 0x20, 60, 9, 0xC4, 7]));
    }

    [Fact]
    public void AuthOkFromOlderHostMeansNoTouchInput()
    {
        var old = AuthOkPayload.Decode(GoldenVectorsTests.Vector("auth_ok_v1"));
        Assert.Equal(InputState.Unavailable, old.InputState);
        Assert.Equal(AudioState.Unavailable, old.AudioState);
        var full = AuthOkPayload.Decode(GoldenVectorsTests.Vector("auth_ok_pairing"));
        Assert.Equal(InputState.Active, full.InputState);
        Assert.Equal(AudioState.Off, full.AudioState);
        Assert.Equal(0x1122_3344_5566_7788UL, full.SessionId);
    }

    [Fact]
    public void InputPayloadsRoundTripAndRejectBadValues()
    {
        Assert.Equal(new InputPointerPayload(PointerAction.DownDragHere, PointerButton.Right, 0x1234, 0xFEDC),
            InputPointerPayload.Decode(GoldenVectorsTests.Vector("input_pointer")));
        Assert.Equal(new InputScrollPayload(ScrollPhase.Momentum, -1_234, 32_000, 100, 65_535),
            InputScrollPayload.Decode(GoldenVectorsTests.Vector("input_scroll")));
        Assert.Equal(new InputSwipeTrackPayload(SwipeTrackPhase.Ended, SwipeAxis.Horizontal, -20_000, 123_456, 1, 2),
            InputSwipeTrackPayload.Decode(GoldenVectorsTests.Vector("input_swipe_track")));
        Assert.Equal("Halo ✓ 👋\n", InputTextPayload.Decode(GoldenVectorsTests.Vector("input_text")).Text);
        Assert.Equal(new InputMouseRelPayload(-5, 7, MouseButtons.Left | MouseButtons.Back, -2, 1),
            InputMouseRelPayload.Decode(GoldenVectorsTests.Vector("input_mouse_rel")));
        Assert.Equal(new InputHardwareKeyPayload(true, true, 126, HardwareKeyModifiers.Shift | HardwareKeyModifiers.Command),
            InputHardwareKeyPayload.Decode(GoldenVectorsTests.Vector("input_hardware_key")));

        Assert.Throws<ProtocolException>(() => InputPointerPayload.Decode([9, 0, 0, 0, 0, 0]));
        Assert.Throws<ProtocolException>(() => InputPointerPayload.Decode([0, 2, 0, 0, 0, 0]));
        Assert.Throws<ProtocolException>(() => InputScrollPayload.Decode([0, 0, 0, 0, 0, 0, 0, 0, 0]));
        Assert.Throws<ProtocolException>(() => InputSwipePayload.Decode([0, 1, 0, 0, 0, 0]));
        Assert.Throws<ProtocolException>(() => InputKeyPayload.Decode([5]));
        Assert.Throws<ProtocolException>(() => InputHardwareKeyPayload.Decode([1, 0, 128, 0]));
        Assert.Throws<ProtocolException>(() => InputTextPayload.Decode([0, 0, 2, 0xC3, 0x28]));
        Assert.Throws<ProtocolException>(() => InputPointerPayload.Decode([0, 0, 0]));
    }

    [Fact]
    public void UpdateParamsValidation()
    {
        Assert.Equal(new UpdateParamsPayload(30, 1_500), UpdateParamsPayload.Decode(GoldenVectorsTests.Vector("update_params")).Validated());
        Assert.Throws<ProtocolException>(() => new UpdateParamsPayload(45, 1_500).Validated());
        Assert.Throws<ProtocolException>(() => new UpdateParamsPayload(30, 9_000).Validated());
    }
}

public sealed class VideoTransportTests
{
    [Fact]
    public void FragmentsCarryFullPayloadsAndReassemble()
    {
        var frame = Enumerable.Range(0, ProtocolConstants.MaxUdpPayload + 1).Select(i => (byte)i).ToArray();
        var datagrams = PacketFragmenter.Fragment(frame, 7, 3, 11, isKeyframe: false);
        Assert.Equal(2, datagrams.Count);
        Assert.Equal(ProtocolConstants.MaxUdpDatagram, datagrams[0].Length);
        var h0 = UdpVideoHeader.Decode(datagrams[0])!.Value;
        var h1 = UdpVideoHeader.Decode(datagrams[1])!.Value;
        Assert.Equal(VideoFlags.None, h0.Flags);
        Assert.Equal(VideoFlags.EndOfFrame, h1.Flags);
        var joined = datagrams.SelectMany(d => d.Skip(ProtocolConstants.UdpHeaderSize)).ToArray();
        Assert.Equal(frame, joined);
        Assert.Single(PacketFragmenter.Fragment(new byte[ProtocolConstants.MaxUdpPayload], 1, 1, 1, true));
        Assert.Empty(PacketFragmenter.Fragment([], 1, 1, 1, true));
        Assert.Empty(PacketFragmenter.Fragment(new byte[ProtocolConstants.MaxFrameBytes + 1], 1, 1, 1, true));
    }

    [Fact]
    public void UdpHeaderRejectsCorruptValues()
    {
        var good = GoldenVectorsTests.Vector("udp_fragment_0");
        Assert.NotNull(UdpVideoHeader.Decode(good));
        var badMagic = (byte[])good.Clone();
        badMagic[0] = 0;
        Assert.Null(UdpVideoHeader.Decode(badMagic));
        var zeroCount = (byte[])good.Clone();
        zeroCount[18] = 0;
        zeroCount[19] = 0;
        Assert.Null(UdpVideoHeader.Decode(zeroCount));
        var indexPastCount = (byte[])good.Clone();
        indexPastCount[17] = 9;
        Assert.Null(UdpVideoHeader.Decode(indexPastCount));
        Assert.Null(UdpVideoHeader.Decode(good.AsSpan(0, 27)));
    }

    private const ulong Ms = 1_000_000;

    [Fact]
    public void PacerFollowsTheMacHostRules()
    {
        var pacer = new VideoPacer();
        Assert.True(pacer.HasRoom(0));
        Assert.True(pacer.Accepts(5 * VideoPacer.HardCapBytes));
        pacer.NoteSent(1, 1_000, 0);
        pacer.NoteSent(2, 2_000, 10 * Ms);
        pacer.NoteSent(3, 3_000, 20 * Ms);
        Assert.True(pacer.HasRoom(299 * Ms));
        Assert.False(pacer.HasRoom(300 * Ms));
        Assert.True(pacer.Ack(2, 90 * Ms));
        Assert.Equal(1, pacer.UnackedFrames);
        Assert.Equal(3_000, pacer.UnackedBytes);
        Assert.Equal(80 * Ms, pacer.MinRttNs);
        Assert.Equal(180 * Ms, pacer.MaxQueueAgeNs);
        Assert.False(pacer.Ack(2, 95 * Ms));

        var soft = new VideoPacer();
        soft.NoteSent(1, VideoPacer.SoftCapBytes, 0);
        Assert.False(soft.HasRoom(Ms));
        Assert.True(soft.Accepts(50_000));
        Assert.False(soft.Accepts(VideoPacer.HardCapBytes));

        var wrap = new VideoPacer();
        wrap.NoteSent(uint.MaxValue, 100, 0);
        wrap.NoteSent(0, 100, Ms);
        wrap.NoteSent(1, 100, 2 * Ms);
        wrap.Ack(0, 10 * Ms);
        Assert.Equal(1, wrap.UnackedFrames);

        var slow = new VideoPacer();
        uint seq = 0;
        void RoundTrip(ulong start, ulong rtt)
        {
            seq++;
            slow.NoteSent(seq, 100, start);
            slow.Ack(seq, start + rtt);
        }
        RoundTrip(0, 20 * Ms);
        RoundTrip(11_000 * Ms, 200 * Ms);
        Assert.Equal(20 * Ms, slow.MinRttNs);
        RoundTrip(22_000 * Ms, 200 * Ms);
        Assert.Equal(200 * Ms, slow.MinRttNs);
    }

    [Fact]
    public void IdrThrottleAllowsOnePer150Ms()
    {
        var throttle = new IdrThrottle();
        Assert.True(throttle.ShouldAllow(1_000 * Ms));
        Assert.False(throttle.ShouldAllow(1_100 * Ms));
        Assert.True(throttle.ShouldAllow(1_150 * Ms));
        throttle.Reset();
        Assert.True(throttle.ShouldAllow(1_151 * Ms));
    }

    [Fact]
    public void AssemblerRewritesSpsAndMakesKeyframesSelfContained()
    {
        var assembler = new AccessUnitAssembler();
        var changes = new List<(byte[] Sps, byte[] Pps)>();
        assembler.ParameterSetsChanged += (s, p) => changes.Add((s, p));
        var sps = GoldenVectorsTests.Vector("sps_in_constructed_no_vui");
        byte[] pps = [0x68, 0xCE, 0x3C, 0x80];
        byte[] aud = [0x09, 0xF0];
        byte[] sei = [0x06, 0x05, 0x01, 0x00];
        byte[] idr = [0x65, 0x88, 0x84];
        byte[] slice = [0x41, 0x9A, 0x02];

        var key = assembler.Assemble([aud, sps, pps, sei, idr]);
        Assert.NotNull(key);
        Assert.True(key.Value.IsKeyframe);
        var nals = AnnexB.NalUnits(key.Value.Data);
        Assert.Equal(GoldenVectorsTests.Vector("sps_out_constructed_no_vui"), nals[0]);
        Assert.Equal(pps, nals[1]);
        Assert.Equal(idr, nals[2]);
        Assert.Equal(3, nals.Count);
        Assert.Single(changes);

        var p = assembler.Assemble([aud, slice]);
        Assert.False(p!.Value.IsKeyframe);
        Assert.Equal([0, 0, 0, 1, 0x41, 0x9A, 0x02], p.Value.Data);

        // The same parameter sets again do not count as a change; a lone parameter set yields no frame.
        Assert.NotNull(assembler.Assemble([sps, pps, idr]));
        Assert.Single(changes);
        Assert.Null(assembler.Assemble([sps, pps]));
    }

    [Fact]
    public void AnnexBSplitsThreeAndFourByteStartCodes()
    {
        byte[] stream = [0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xCE, 0, 0, 0, 1, 0x65, 0x00, 0x01];
        var nals = AnnexB.NalUnits(stream);
        Assert.Equal(3, nals.Count);
        Assert.Equal([0x67, 0x42], nals[0]);
        Assert.Equal([0x68, 0xCE], nals[1]);
        Assert.Equal([0x65, 0x00, 0x01], nals[2]);
    }

    [Fact]
    public void SpsParsesTheRealVideoToolboxSample()
    {
        var info = H264SpsRewriter.Parse(GoldenVectorsTests.Vector("sps_in_videotoolbox"));
        Assert.NotNull(info);
        Assert.Equal(66u, info.ProfileIdc);
        Assert.Equal(1280, info.Width);
        Assert.Equal(800, info.Height);
        Assert.Equal(6u, info.ColourMatrix);
        Assert.Equal(0u, info.Restriction!.MaxNumReorderFrames);
        var rewritten = H264SpsRewriter.Parse(GoldenVectorsTests.Vector("sps_out_constructed_vui_timing"));
        Assert.Equal(2u, rewritten!.Restriction!.MaxDecFrameBuffering);
        Assert.Equal(720, rewritten.Height);
        Assert.Equal(120u, rewritten.Timing!.TimeScale);
        Assert.Null(H264SpsRewriter.WithLowLatencyVui([0x68, 0xCE]));
        Assert.Null(H264SpsRewriter.WithLowLatencyVui([]));
    }
}

public sealed class SecurityTests
{
    [Fact]
    public void PinAndSecretRules()
    {
        for (var i = 0; i < 50; i++) Assert.True(PairingCrypto.IsValidPin(PairingCrypto.GeneratePin6()));
        Assert.False(PairingCrypto.IsValidPin("12345"));
        Assert.False(PairingCrypto.IsValidPin("12345a"));
        Assert.True(PairingCrypto.IsValidSecret("123456"));
        Assert.True(PairingCrypto.IsValidSecret("kata sandi panjang"));
        Assert.False(PairingCrypto.IsValidSecret("pendek"));
        Assert.False(PairingCrypto.IsValidSecret("dua belas\tkarakter"));
        Assert.False(TunnelConfig.IsValidTunnelSecret("123456"));
        Assert.True(TunnelConfig.IsValidTunnelSecret(TunnelConfig.GenerateTunnelPassphrase()));
    }

    [Fact]
    public void ProofVerifiesOnlyWithTheRightSecret()
    {
        var nonce = PairingCrypto.GenerateNonce32();
        var proof = PairingCrypto.ComputeProof("123456", nonce);
        Assert.True(PairingCrypto.VerifyProof("123456", nonce, proof));
        Assert.False(PairingCrypto.VerifyProof("654321", nonce, proof));
        Assert.False(PairingCrypto.VerifyProof("123456", nonce, proof.AsSpan(0, 31)));
    }

    [Fact]
    public void RateLimiterBlocksAfterFiveFailuresForThirtySeconds()
    {
        var limiter = new AuthRateLimiter();
        for (ulong i = 0; i < 4; i++) limiter.RecordFailure("10.0.0.2", 1_000 + i);
        Assert.False(limiter.IsBlocked("10.0.0.2", 1_010));
        limiter.RecordFailure("10.0.0.2", 1_011);
        Assert.True(limiter.IsBlocked("10.0.0.2", 1_012));
        Assert.False(limiter.IsBlocked("10.0.0.3", 1_012));
        Assert.False(limiter.IsBlocked("10.0.0.2", 31_011));

        var windowed = new AuthRateLimiter();
        for (ulong i = 0; i < 4; i++) windowed.RecordFailure("x", i);
        windowed.RecordFailure("x", 61_000);
        Assert.False(windowed.IsBlocked("x", 61_001));
        windowed.RecordSuccess("x");
    }

    [Fact]
    public void StorePersistsHostIdAndCapsDevices()
    {
        var path = Path.Combine(Path.GetTempPath(), $"tabmon-store-{Guid.NewGuid():N}.json");
        try
        {
            var store = new PairedDeviceStore(path);
            var hostId = store.HostId;
            store.Remember([1, 2, 3], "Tab", [9, 9]);
            var again = new PairedDeviceStore(path);
            Assert.Equal(hostId, again.HostId);
            Assert.Equal([9, 9], again.KeyFor([1, 2, 3]));
            Assert.Contains("\"approvedAt\": \"", File.ReadAllText(path));
            for (var i = 0; i < 12; i++) again.Remember([(byte)i, 0xAA], $"T{i}", [1], DateTimeOffset.UnixEpoch.AddDays(i));
            Assert.Equal(PairedDeviceStore.MaxDevices, again.Devices.Count);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public void NamesAreSanitizedAndUtf8PrefixKeepsCharactersWhole()
    {
        Assert.Equal("Tablet", DevicePairing.SanitizeName(" \u0007\t ", "Tablet"));
        Assert.Equal("Tab A", DevicePairing.SanitizeName("Tab​ A\n", "x"));
        Assert.Equal(new string('a', 40), DevicePairing.SanitizeName(new string('a', 50), "x"));
        Assert.Equal("ab"u8.ToArray(), DevicePairing.Utf8Prefix("ab✓", 4));
        Assert.Equal("ab✓"u8.ToArray(), DevicePairing.Utf8Prefix("ab✓", 5));
    }
}

public sealed class NetworkTests
{
    [Theory]
    [InlineData("127.0.0.1", AddressClassifier.Kind.Loopback)]
    [InlineData("::1", AddressClassifier.Kind.Loopback)]
    [InlineData("[::1]", AddressClassifier.Kind.Loopback)]
    [InlineData("100.64.1.2", AddressClassifier.Kind.Vpn)]
    [InlineData("fd00::1", AddressClassifier.Kind.Vpn)]
    [InlineData("192.168.1.10", AddressClassifier.Kind.Lan)]
    [InlineData("10.1.2.3", AddressClassifier.Kind.Lan)]
    [InlineData("172.20.0.1", AddressClassifier.Kind.Lan)]
    [InlineData("fe80::1%en0", AddressClassifier.Kind.Lan)]
    [InlineData("8.8.8.8", AddressClassifier.Kind.PublicAddr)]
    [InlineData("1.2", AddressClassifier.Kind.Hostname)]
    [InlineData("tabmon.local", AddressClassifier.Kind.Hostname)]
    public void ClassifiesAddresses(string address, AddressClassifier.Kind kind) =>
        Assert.Equal(kind, AddressClassifier.Classify(null, address));

    [Fact]
    public void ParseTunnelUrlAcceptsWssAndLoopbackWsOnly()
    {
        var wss = TunnelConfig.ParseTunnelUrl("  WSS://tabmon.example.com  ");
        Assert.Equal("wss://tabmon.example.com/", wss?.UrlString);
        Assert.Equal((ushort)443, wss?.Port);
        var custom = TunnelConfig.ParseTunnelUrl("wss://sub.domain.test:8443/ws/tabmon?v=1");
        Assert.Equal("/ws/tabmon?v=1", custom?.Path);
        Assert.Equal((ushort)8443, custom?.Port);
        Assert.Equal("::1", TunnelConfig.ParseTunnelUrl("ws://[::1]:47911/stream")?.Host);
        Assert.NotNull(TunnelConfig.ParseTunnelUrl("ws://localhost:47911"));
        Assert.Null(TunnelConfig.ParseTunnelUrl("ws://example.com"));
        Assert.Null(TunnelConfig.ParseTunnelUrl("ws://192.168.1.7:47911"));
        Assert.Null(TunnelConfig.ParseTunnelUrl("https://tabmon.example.com"));
        Assert.Null(TunnelConfig.ParseTunnelUrl("wss://"));
        Assert.Null(TunnelConfig.ParseTunnelUrl("wss://user:pass@tabmon.example.com"));
        Assert.Null(TunnelConfig.ParseTunnelUrl("wss://tabmon.example.com:99999"));
    }

    [Fact]
    public void QuickTunnelUrlIsFoundInCloudflaredOutput()
    {
        const string log = "INF |  https://quiet-river-42.trycloudflare.com                        |\nINF https://api.trycloudflare.com";
        Assert.Equal("wss://quiet-river-42.trycloudflare.com", TunnelConfig.ParseQuickTunnelUrl(log));
        Assert.Null(TunnelConfig.ParseQuickTunnelUrl("https://api.trycloudflare.com"));
    }

    [Fact]
    public void QrRoundTripsEveryRouteInOrderAndDropsInvalidOnes()
    {
        var uri = System.Text.Encoding.UTF8.GetString(GoldenVectorsTests.Vector("qr_uri_utf8"));
        var decoded = QrPayload.DecodeUri(uri);
        Assert.NotNull(decoded);
        Assert.Equal(3, decoded.Routes.Count);
        Assert.Equal(QrPayload.Mode.Wss, decoded.Routes[2].Mode);
        Assert.Equal("wss://tabmon.example.workers.dev/", decoded.Routes[2].Host);

        var pinOnly = QrPayload.FromRoutes([
            new QrPayload.Route(QrPayload.Mode.Lan, "192.168.1.42", 47_910),
            new QrPayload.Route(QrPayload.Mode.Wss, "wss://x.example.com", 443),
        ], "123456");
        Assert.NotNull(pinOnly);
        Assert.Single(pinOnly.Routes);
        Assert.Null(QrPayload.FromRoutes([new QrPayload.Route(QrPayload.Mode.Usb, "192.168.1.2", 1)], "123456"));
    }

    [Fact]
    public void TextSplitsIntoReturnKeysAndWholeGraphemes()
    {
        var segments = InputMapping.SplitTextSegments("ab\r\ncd👋👋", maxUtf16Units: 4);
        Assert.Equal(4, segments.Count);
        Assert.Equal(new TextSegment.Text("ab"), segments[0]);
        Assert.IsType<TextSegment.ReturnKey>(segments[1]);
        Assert.Equal(new TextSegment.Text("cd👋"), segments[2]);
        Assert.Equal(new TextSegment.Text("👋"), segments[3]);
    }

    [Fact]
    public void ClickCounterCountsDoubleAndTripleClicks()
    {
        var counter = new ClickCounter();
        Assert.Equal(1, counter.Press(PointerButton.Left, new PointD(10, 10), 0, 0.5));
        Assert.Equal(2, counter.Press(PointerButton.Left, new PointD(12, 10), 0.2, 0.5));
        Assert.Equal(3, counter.Press(PointerButton.Left, new PointD(12, 11), 0.4, 0.5));
        Assert.Equal(3, counter.Press(PointerButton.Left, new PointD(12, 11), 0.6, 0.5));
        Assert.Equal(1, counter.Press(PointerButton.Right, new PointD(12, 11), 0.7, 0.5));
        Assert.Equal(1, counter.Press(PointerButton.Right, new PointD(100, 11), 0.8, 0.5));
    }

    [Fact]
    public void PointsStayInsideTheDisplayAndClampAcrossDisplays()
    {
        var bounds = new RectD(1920, 0, 1280, 800);
        Assert.Equal(new PointD(1920, 0), InputMapping.Point(0, 0, bounds));
        Assert.Equal(new PointD(3199, 799), InputMapping.Point(65_535, 65_535, bounds));
        var displays = new[] { new RectD(0, 0, 1920, 1080), bounds };
        Assert.Equal(new PointD(1919, 1079), InputMapping.Clamp(new PointD(1950, 2000), displays));
        Assert.Equal(new PointD(2000, 100), InputMapping.Clamp(new PointD(2000, 100), displays));
    }
}
