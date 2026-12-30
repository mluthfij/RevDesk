using TabMon.Core;

namespace TabMon.Host.Tests;

/// <summary>The whole host (control server, session, video path) against an in-process fake tablet.</summary>
public sealed class HostSessionTests
{
    private static HelloPayload TcpHello(ClientCapabilities caps = ClientCapabilities.None, ClientCapabilitiesExt ext = ClientCapabilitiesExt.None) =>
        new(0, 1280, 800, 60, 2500, TransportMode.Tcp, caps, ext);

    private static HelloPayload UdpHello(ushort port, ClientCapabilities caps = ClientCapabilities.None) =>
        new(port, 1280, 800, 30, 1500, TransportMode.Udp, caps);

    [Fact]
    public async Task ClipboardFollowsHostSwitchAndReceivesUtf8Text()
    {
        var received = new System.Collections.Concurrent.ConcurrentQueue<string>();
        using var host = new TestHost(pairing: true, writeClipboard: (_, text) => received.Enqueue(text));
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        var hello = TcpHello(ClientCapabilities.Pairing, ClientCapabilitiesExt.Clipboard);
        var identity = new HelloIdentity(new byte[HelloIdentity.IdSize], "Test tablet");
        var reply = await tablet.HandshakeAsync(host.Pin, hello, identity);
        Assert.Equal(ControlMessageType.AuthOk, reply.Type);
        Assert.Equal(new byte[] { 1 }, (await tablet.ExpectAsync(ControlMessageType.ClipboardStatus)).Payload);

        host.Session.SetClipboardFromTabletEnabled(false);
        Assert.Equal(new byte[] { 0 }, (await tablet.ExpectAsync(ControlMessageType.ClipboardStatus)).Payload);
        await tablet.SendAsync(ControlMessageType.ClipboardData, [1, .. "Ignore me"u8]);
        await tablet.SendAsync(ControlMessageType.Ping, new PingPayload(1).Encode());
        await tablet.ExpectAsync(ControlMessageType.Pong);
        _ = host.Session.Status;
        Assert.Empty(received);

        host.Session.SetClipboardFromTabletEnabled(true);
        Assert.Equal(new byte[] { 1 }, (await tablet.ExpectAsync(ControlMessageType.ClipboardStatus)).Payload);
        await tablet.SendAsync(ControlMessageType.ClipboardData, [1, 0xff]);
        await tablet.SendAsync(ControlMessageType.ClipboardData, [1, .. "Salin ✓"u8]);
        await TestHost.EventuallyAsync(() => received.Count, count => count > 0, "clipboard text");
        Assert.Equal("Salin ✓", Assert.Single(received));
    }

    [Fact]
    public async Task TcpStreamStartsWithASelfContainedKeyframe()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);

        var reply = await tablet.HandshakeAsync(host.Pin, TcpHello());
        Assert.Equal(ControlMessageType.AuthOk, reply.Type);
        var ok = AuthOkPayload.Decode(reply.Payload);
        Assert.Equal(TransportMode.Tcp, ok.Transport);
        Assert.Equal((1280, 800, 60), (ok.Width, ok.Height, (int)ok.Fps));
        Assert.Equal(InputState.Unavailable, ok.InputState);
        Assert.Equal(AudioState.Unavailable, ok.AudioState);

        var (first, firstFrame) = await tablet.ReceiveTcpFrameAsync();
        Assert.True(first.Flags.HasFlag(VideoFlags.Keyframe));
        Assert.Equal([AnnexB.NalSps, AnnexB.NalPps, AnnexB.NalIdr], FakeTablet.NalTypes(firstFrame));
        Assert.Equal(SyntheticEncoder.RewrittenSps, AnnexB.NalUnits(firstFrame)[0]);

        var (second, secondFrame) = await tablet.ReceiveTcpFrameAsync();
        Assert.False(second.Flags.HasFlag(VideoFlags.Keyframe));
        Assert.Equal(first.FrameSeq + 1, second.FrameSeq);
        Assert.True(second.PtsUs > first.PtsUs);
        Assert.Equal([AnnexB.NalSlice], FakeTablet.NalTypes(secondFrame));

        var config = (await tablet.ExpectAsync(ControlMessageType.VideoConfig)) is var frame
            ? VideoConfigPayload.Decode(frame.Payload) : null;
        Assert.NotNull(config);
        Assert.Equal(SyntheticEncoder.RewrittenSps, config.Sps);
        Assert.Equal(SyntheticEncoder.Pps, config.Pps);

        var status = await TestHost.EventuallyAsync(() => host.Session.Status, s => s.ClientIP is not null, "session status");
        Assert.Equal("USB", status.ActiveConnection); // loopback counts as the USB cable bridge
        Assert.Equal(TransportMode.Tcp, status.Transport);
    }

    [Fact]
    public async Task UdpStreamFragmentsFramesForTheNegotiatedSession()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port, withUdp: true);

        var reply = await tablet.HandshakeAsync(host.Pin, UdpHello(tablet.UdpPort));
        var ok = AuthOkPayload.Decode(reply.Payload);
        Assert.Equal(TransportMode.Udp, ok.Transport);
        Assert.Equal(30, ok.Fps);

        var (key, keyFrame) = await tablet.ReceiveUdpFrameAsync();
        Assert.True(key.Flags.HasFlag(VideoFlags.Keyframe));
        Assert.Equal(ok.SessionId, key.SessionId);
        Assert.True(key.FragCount >= 3, $"a 3 KB keyframe should take several datagrams, got {key.FragCount}");
        Assert.Equal([AnnexB.NalSps, AnnexB.NalPps, AnnexB.NalIdr], FakeTablet.NalTypes(keyFrame));

        var (next, _) = await tablet.ReceiveUdpFrameAsync();
        Assert.False(next.Flags.HasFlag(VideoFlags.Keyframe));
        Assert.Equal(key.FrameSeq + 1, next.FrameSeq);
    }

    [Fact]
    public async Task UpdateParamsChangesTheStreamRate()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        await tablet.HandshakeAsync(host.Pin, TcpHello());
        await tablet.ReceiveTcpFrameAsync();

        await tablet.SendAsync(ControlMessageType.UpdateParams, new UpdateParamsPayload(15, 800).Encode());
        var status = await TestHost.EventuallyAsync(() => host.Session.Status, s => s.TargetFps == 15, "fps update");
        Assert.Equal(800, status.BitrateKbps);
        Assert.True(host.Platform.Encoders.Last().Fps == 15);
    }

    [Fact]
    public async Task WrongPinIsRejectedThenTheAddressIsBlocked()
    {
        using var host = new TestHost();
        for (var attempt = 0; attempt < 5; attempt++)
        {
            await using var tablet = await FakeTablet.ConnectAsync(host.Port);
            var reply = await tablet.HandshakeAsync("000000", TcpHello());
            Assert.Equal(ControlMessageType.AuthFail, reply.Type);
            Assert.Equal((byte)AuthFailReason.BadPin, reply.Payload[0]);
            Assert.True(await tablet.ClosedByHostAsync(), "the host closes a rejected connection");
        }
        await using var blocked = await FakeTablet.ConnectAsync(host.Port);
        var refusal = await blocked.HandshakeAsync(host.Pin, TcpHello());
        Assert.Equal(ControlMessageType.AuthFail, refusal.Type);
        Assert.Equal((byte)AuthFailReason.RateLimited, refusal.Payload[0]);
    }

    [Fact]
    public async Task PingIsAnsweredWithTheSamePayload()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        await tablet.HandshakeAsync(host.Pin, TcpHello());
        var ping = new PingPayload(0x1122_3344_5566_7788).Encode();
        await tablet.SendAsync(ControlMessageType.Ping, ping);
        var pong = await tablet.ExpectAsync(ControlMessageType.Pong);
        Assert.Equal(ping, pong.Payload);
    }

    [Fact]
    public async Task RequestIdrBringsAKeyframe()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        await tablet.HandshakeAsync(host.Pin, TcpHello());
        var (first, _) = await tablet.ReceiveTcpFrameAsync();
        Assert.True(first.Flags.HasFlag(VideoFlags.Keyframe));
        var (second, _) = await tablet.ReceiveTcpFrameAsync();
        Assert.False(second.Flags.HasFlag(VideoFlags.Keyframe));

        await tablet.SendAsync(ControlMessageType.RequestIdr, new RequestIdrPayload(second.FrameSeq).Encode());
        for (var i = 0; i < 30; i++)
        {
            var (header, frame) = await tablet.ReceiveTcpFrameAsync();
            if (!header.Flags.HasFlag(VideoFlags.Keyframe)) continue;
            Assert.Equal([AnnexB.NalSps, AnnexB.NalPps, AnnexB.NalIdr], FakeTablet.NalTypes(frame));
            return;
        }
        Assert.Fail("no keyframe within 30 frames of REQUEST_IDR");
    }

    [Fact]
    public async Task TouchesReachTheInjectorAndTheLockIsOfferedAsUnavailable()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        var reply = await tablet.HandshakeAsync(host.Pin, TcpHello(ClientCapabilities.TouchInput | ClientCapabilities.InputLock));
        Assert.Equal(InputState.DryRun, AuthOkPayload.Decode(reply.Payload).InputState);

        var lockStatus = InputLockStatusPayload.Decode((await tablet.ExpectAsync(ControlMessageType.InputLockStatus)).Payload);
        Assert.Equal(InputLockState.Unavailable, lockStatus.State);

        var pointer = new InputPointerPayload(PointerAction.Down, PointerButton.Left, 32_768, 16_384);
        await tablet.SendAsync(ControlMessageType.InputPointer, pointer.Encode());
        await TestHost.EventuallyAsync(() => host.Platform.Injector.Events.Contains(pointer), found => found, "pointer at the injector");
        Assert.Equal(InjectorMode.DryRun, host.Platform.Injector.Mode);
    }

    [Fact]
    public async Task TouchesFromATabletWithoutTouchCapabilityAreIgnored()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        await tablet.HandshakeAsync(host.Pin, TcpHello());
        await tablet.SendAsync(ControlMessageType.InputPointer, new InputPointerPayload(PointerAction.Down, PointerButton.Left, 1, 1).Encode());
        await tablet.SendAsync(ControlMessageType.Ping, new PingPayload(1).Encode());
        await tablet.ExpectAsync(ControlMessageType.Pong); // the pointer was handled (and dropped) before the ping
        Assert.DoesNotContain(host.Platform.Injector.Events, e => e is InputPointerPayload);
    }

    [Fact]
    public async Task AcknowledgedTcpVideoIsPacedByTheTablet()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        await tablet.HandshakeAsync(host.Pin, TcpHello(ClientCapabilities.SwipeTracking));
        var features = InputFeaturesPayload.Decode((await tablet.ExpectAsync(ControlMessageType.InputFeatures)).Payload);
        Assert.True(features.Features.HasFlag(HostInputFeatures.VideoAck));

        // Acknowledge a few frames: the stream flows.
        uint last = 0;
        for (var i = 0; i < 5; i++)
        {
            var (header, _) = await tablet.ReceiveTcpFrameAsync();
            last = header.FrameSeq;
            await tablet.SendAsync(ControlMessageType.VideoAck, new VideoAckPayload(last).Encode());
        }

        // Stop acknowledging: within a round trip plus slack (150 ms on loopback) the host stops encoding.
        var stalled = false;
        var unacked = 0;
        try
        {
            for (var i = 0; i < 200; i++)
            {
                var (header, _) = await tablet.ReceiveTcpFrameAsync(timeoutMs: 600);
                last = header.FrameSeq;
                unacked++;
            }
        }
        catch (TimeoutException)
        {
            stalled = true;
        }
        Assert.True(stalled, "the host kept sending although the tablet stopped acknowledging");
        Assert.InRange(unacked, 1, 30);

        // One acknowledgement of everything received lets the newest screen through at once.
        await tablet.SendAsync(ControlMessageType.VideoAck, new VideoAckPayload(last).Encode());
        var (resumed, _) = await tablet.ReceiveTcpFrameAsync(timeoutMs: 1_000);
        Assert.Equal(last + 1, resumed.FrameSeq);
    }

    [Fact]
    public async Task PairingRemembersTheTabletAndAcceptsItsDeviceKey()
    {
        using var host = new TestHost(pairing: true);
        var identity = new HelloIdentity([.. Enumerable.Range(1, 16).Select(i => (byte)i)], "Tes Tablet");
        var hello = TcpHello(ClientCapabilities.Pairing);
        byte[] deviceKey;

        await using (var tablet = await FakeTablet.ConnectAsync(host.Port))
        {
            var reply = await tablet.HandshakeAsync(host.Pin, hello, identity);
            Assert.Equal(ControlMessageType.AuthOk, reply.Type);
            var challenge = tablet.LastChallenge;
            Assert.Equal(32 + 1 + 16, challenge.Length);
            Assert.Equal(0, challenge[32]); // not known yet
            var hostId = challenge[33..49];
            Assert.Equal(host.Store!.HostId, hostId);
            var extension = reply.Payload[AuthOkPayload.Size..];
            Assert.Equal((byte)PairingStatus.NewlyPaired, extension[0]);
            Assert.Equal(hostId, extension[1..17]);
            Assert.Equal("TabMon Test", System.Text.Encoding.UTF8.GetString(extension.AsSpan(18, extension[17])));
            deviceKey = DevicePairing.DeriveDeviceKey(host.Pin, challenge[..32], identity.DeviceId, hostId);
            await tablet.SendAsync(ControlMessageType.Disconnect);
        }
        var saved = Assert.Single(host.Store!.Devices);
        Assert.Equal("Tes Tablet", saved.Name);

        await TestHost.EventuallyAsync(() => host.Session.Status, s => s.ClientIP is null, "first session to end");
        await using (var tablet = await FakeTablet.ConnectAsync(host.Port))
        {
            var reply = await tablet.HandshakeAsync("wrong!", hello, identity, deviceKey);
            Assert.Equal(ControlMessageType.AuthOk, reply.Type);
            Assert.Equal(1, tablet.LastChallenge[32]); // known device
            Assert.Equal((byte)PairingStatus.Paired, reply.Payload[AuthOkPayload.Size]);
            var status = await TestHost.EventuallyAsync(() => host.Session.Status, s => s.ActiveDeviceId is not null, "paired session");
            Assert.Equal(saved.Id, status.ActiveDeviceId);
        }
    }

    [Fact]
    public async Task DisconnectEndsTheSessionAndStopsTheEncoder()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        await tablet.HandshakeAsync(host.Pin, TcpHello());
        await tablet.ReceiveTcpFrameAsync();
        Assert.True(host.Platform.KeepAwake);

        await tablet.SendAsync(ControlMessageType.Disconnect);
        var status = await TestHost.EventuallyAsync(() => host.Session.Status, s => s.ClientIP is null, "session end");
        Assert.Null(status.Transport);
        Assert.False(host.Platform.KeepAwake);
    }

    [Fact]
    public async Task HostToTabletMessageTypesFromTheTabletCloseTheConnection()
    {
        using var host = new TestHost();
        await using var tablet = await FakeTablet.ConnectAsync(host.Port);
        await tablet.SendAsync(ControlMessageType.AuthOk, new byte[16]);
        Assert.True(await tablet.ClosedByHostAsync());
    }

    [Fact]
    public async Task TheWebSocketTunnelCarriesTheSessionOverTcp()
    {
        using var host = new TestHost(pin: "kata sandi panjang", tunnel: true);
        Assert.NotNull(host.Session.TunnelPort);
        await using var tablet = await FakeTablet.ConnectWebSocketAsync(host.Session.TunnelPort!.Value);

        // A tablet asking for UDP through the tunnel still gets TCP: datagrams cannot cross it.
        var reply = await tablet.HandshakeAsync(host.Pin, UdpHello(40_000));
        Assert.Equal(ControlMessageType.AuthOk, reply.Type);
        Assert.Equal(TransportMode.Tcp, AuthOkPayload.Decode(reply.Payload).Transport);

        var (first, _) = await tablet.ReceiveTcpFrameAsync();
        Assert.True(first.Flags.HasFlag(VideoFlags.Keyframe));
        var status = await TestHost.EventuallyAsync(() => host.Session.Status, s => s.ClientIP is not null, "tunnel session");
        Assert.Equal("WSS", status.ActiveConnection);
        Assert.Equal("tunnel", status.ClientIP);
    }

    [Fact]
    public void TheTunnelRefusesASixDigitPin() =>
        Assert.Throws<ArgumentException>(() => new ControlServer(0, "123456", "x", tunnelPort: 0));
}
