using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using TabMon.Core;

namespace TabMon.Host.Tests;

public sealed class HostPartsTests
{
    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(60)]
    [InlineData(119)]
    public void FastTestPatternMatchesTheReferencePicture(int index)
    {
        var renderer = new TestPattern.Renderer(320, 240);
        using var frame = renderer.Frame(index);
        Assert.Equal(TestPattern.RenderFrame(320, 240, index, TestPattern.PoolCount), frame.Data);
    }

    [Fact]
    public void TestPatternBuffersAreReusedOnceReleased()
    {
        var renderer = new TestPattern.Renderer(64, 48);
        var first = renderer.Frame(0);
        var data = first.Data;
        first.Dispose();
        using var second = renderer.Frame(1);
        Assert.Same(data, second.Data);
    }

    [Fact]
    public void RetainedFramesRecycleOnlyAfterTheLastRelease()
    {
        var recycled = 0;
        var frame = new Nv12Frame(4, 2, new byte[12], _ => recycled++);
        frame.Retain();
        frame.Dispose();
        Assert.Equal(0, recycled);
        frame.Dispose();
        Assert.Equal(1, recycled);
        Assert.Throws<ObjectDisposedException>(() => frame.Retain());
    }

    [Fact]
    public void AvcCRecordYieldsParameterSetsAndLengthSize()
    {
        byte[] sps = [0x67, 0x42, 0xC0, 0x1E];
        byte[] pps = [0x68, 0xCE, 0x3C, 0x80];
        byte[] record = [1, 0x42, 0xC0, 0x1E, 0xFF, 0xE1, 0, 4, .. sps, 1, 0, 4, .. pps];
        var parsed = FfmpegEncoder.ParseAvcC(record);
        Assert.NotNull(parsed);
        Assert.Equal(sps, parsed.Value.Sps);
        Assert.Equal(pps, parsed.Value.Pps);
        Assert.Equal(4, parsed.Value.NalLengthSize);
        Assert.Null(FfmpegEncoder.ParseAvcC(record.AsSpan(0, 9)));
    }

    [Fact]
    public void LetterboxCentresTheMonitorAndMapsTouchesBack()
    {
        // A 1920x1080 monitor on a 1280x800 tablet: 1280x720 picture, 40 px bars top and bottom.
        var content = DisplayTarget.Letterbox(1920, 1080, 1280, 800);
        Assert.Equal(new RectD(0, 40, 1280, 720), content);
        var target = new DisplayTarget(new RectD(-1920, 0, 1920, 1080), content);
        Assert.Equal(new PointD(-1920, 0), target.ToDesktop(new PointD(0, 40)));
        Assert.Equal(new PointD(-960, 540), target.ToDesktop(new PointD(640, 400)));
        Assert.Equal(new PointD(-1, 1079), target.ToDesktop(new PointD(1280, 800)));
        Assert.Equal(new PointD(-1920, 0), target.ToDesktop(new PointD(0, 0))); // a touch on the bar lands on the edge
    }

    [Fact]
    public void ByteBufferKeepsOrderAcrossCompactionAndGrowth()
    {
        var buffer = new ByteBuffer();
        var expected = new List<byte>();
        var random = new Random(7);
        for (var round = 0; round < 200; round++)
        {
            var chunk = new byte[random.Next(1, 3_000)];
            random.NextBytes(chunk);
            buffer.Append(chunk);
            expected.AddRange(chunk);
            var take = random.Next(0, buffer.Count + 1);
            Assert.Equal(expected.Take(take), buffer.Span[..take].ToArray());
            buffer.Consume(take);
            expected.RemoveRange(0, take);
            Assert.Equal(expected.Count, buffer.Count);
        }
    }

    [Fact]
    public async Task SerialQueueRunsWorkInOrderAndTimersOnItsThread()
    {
        using var queue = new SerialQueue("test");
        var seen = new ConcurrentQueue<int>();
        for (var i = 0; i < 100; i++)
        {
            var n = i;
            queue.Post(() => seen.Enqueue(n));
        }
        queue.Send(() => { });
        Assert.Equal(Enumerable.Range(0, 100), seen);

        var fired = new TaskCompletionSource<bool>();
        queue.PostAfter(TimeSpan.FromMilliseconds(30), () => fired.SetResult(queue.IsCurrent));
        Assert.True(await fired.Task.WaitAsync(TimeSpan.FromSeconds(2)));

        var ticks = 0;
        var timer = queue.CreateTimer(() => ticks++);
        timer.Schedule(TimeSpan.Zero, TimeSpan.FromMilliseconds(10));
        await Task.Delay(200);
        timer.Cancel();
        var afterCancel = queue.Send(() => ticks);
        Assert.InRange(afterCancel, 5, 25);
        await Task.Delay(60);
        Assert.Equal(afterCancel, queue.Send(() => ticks));
    }

    [Fact]
    public void RescheduledOneShotTimerFiresOnlyOnce()
    {
        using var queue = new SerialQueue("test");
        var fired = 0;
        var timer = queue.CreateTimer(() => fired++);
        timer.Schedule(TimeSpan.FromMilliseconds(20));
        timer.Schedule(TimeSpan.FromMilliseconds(40));
        Thread.Sleep(150);
        Assert.Equal(1, queue.Send(() => fired));
    }

    [Fact]
    public async Task WebSocketHandshakeAnswersWithTheRfcAcceptKey()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var accept = Task.Run(async () =>
        {
            using var socket = await listener.AcceptSocketAsync();
            return await WebSocketHandshake.AcceptAsync(socket, CancellationToken.None);
        });
        using var client = new TcpClient();
        await client.ConnectAsync(IPAddress.Loopback, port);
        var stream = client.GetStream();
        // The example key from RFC 6455 section 1.3.
        var request = "GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
        await stream.WriteAsync(Encoding.ASCII.GetBytes(request));
        var response = new byte[512];
        var n = await stream.ReadAsync(response);
        var text = Encoding.ASCII.GetString(response, 0, n);
        Assert.StartsWith("HTTP/1.1 101", text);
        Assert.Contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", text);
        Assert.NotNull(await accept);
    }

    [Fact]
    public async Task WebSocketHandshakeRejectsAPlainHttpRequest()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var accept = Task.Run(async () =>
        {
            using var socket = await listener.AcceptSocketAsync();
            return await WebSocketHandshake.AcceptAsync(socket, CancellationToken.None);
        });
        using var client = new TcpClient();
        await client.ConnectAsync(IPAddress.Loopback, port);
        await client.GetStream().WriteAsync("GET / HTTP/1.1\r\nHost: x\r\n\r\n"u8.ToArray());
        Assert.Null(await accept);
    }

    [Fact]
    public void ConnectionKindNamesHowTheTabletCameIn()
    {
        Assert.Equal("WSS", NetworkInfo.ConnectionKind("tunnel", viaTunnel: true));
        Assert.Equal("USB", NetworkInfo.ConnectionKind("127.0.0.1", viaTunnel: false));
        Assert.Equal("VPN", NetworkInfo.ConnectionKind("100.64.1.2", viaTunnel: false));
        Assert.Equal("Internet", NetworkInfo.ConnectionKind("8.8.8.8", viaTunnel: false));
    }

    [Fact]
    public void TxtRecordCarriesVersionSizeAndPairingId()
    {
        var path = Path.Combine(Path.GetTempPath(), $"tabmon-txt-{Guid.NewGuid():N}.json");
        try
        {
            var store = new PairedDeviceStore(path);
            var txt = HostSession.TxtRecord(new HostConfiguration { Pin = "123456", ServiceName = "x", Width = 1280, Height = 800, PairedDevices = store });
            Assert.Equal("1", txt["v"]);
            Assert.Equal("1280", txt["w"]);
            Assert.Equal("800", txt["h"]);
            Assert.Equal(DevicePairing.Hex(store.HostId), txt["id"]);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public async Task UdpSenderFragmentsAFrameToTheTablet()
    {
        using var receiver = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));
        using var sender = new UdpVideoSender();
        sender.Open(IPAddress.Loopback, (ushort)((IPEndPoint)receiver.Client.LocalEndPoint!).Port);
        var frame = RandomNumberGenerator.GetBytes(ProtocolConstants.MaxUdpPayload * 2 + 10);
        Assert.True(sender.Send(frame, sessionId: 42, frameSeq: 7, ptsUs: 99, isKeyframe: true));
        var collected = new List<byte>();
        for (var i = 0; i < 3; i++)
        {
            var result = await receiver.ReceiveAsync().WaitAsync(TimeSpan.FromSeconds(2));
            var header = UdpVideoHeader.Decode(result.Buffer)!.Value;
            Assert.Equal((42UL, 7U, (ushort)i, (ushort)3), (header.SessionId, header.FrameSeq, header.FragIdx, header.FragCount));
            collected.AddRange(result.Buffer[ProtocolConstants.UdpHeaderSize..]);
        }
        Assert.Equal(frame, collected);
        var stats = sender.TakeStats();
        Assert.Equal((1, 3, 0), (stats.Frames, stats.Datagrams, stats.AbortedFrames));
        sender.Close();
        Assert.False(sender.Send(frame, 42, 8, 100, false));
    }
}

/// <summary>The development encoder against the real ffmpeg, when it is installed.</summary>
public sealed class FfmpegEncoderTests
{
    [Fact]
    public async Task EncodesTestPatternIntoSelfContainedLowLatencyFrames()
    {
        Assert.SkipWhen(FfmpegEncoder.Find() is null, "ffmpeg is not installed");
        var frames = new ConcurrentQueue<EncodedFrame>();
        var configs = new ConcurrentQueue<(byte[] Sps, byte[] Pps)>();
        using var encoder = new FfmpegEncoder(new EncoderSettings(320, 240, 30, 800), frames.Enqueue);
        encoder.ParameterSetsChanged += (sps, pps) => configs.Enqueue((sps, pps));
        encoder.Start();
        var renderer = new TestPattern.Renderer(320, 240);
        for (var i = 0; i < 40; i++)
        {
            using var frame = renderer.Frame(i);
            encoder.Encode(frame, (ulong)(i * 33_333));
            await Task.Delay(5);
        }
        await TestHost.EventuallyAsync(() => frames.Count, n => n >= 35, "encoded frames", 10_000);
        var list = frames.ToList();
        var first = list[0];
        Assert.True(first.IsKeyframe);
        Assert.Equal(0UL, first.PtsUs);
        var nals = AnnexB.NalUnits(first.Data);
        Assert.Equal(AnnexB.NalSps, AnnexB.NalType(nals[0]));
        Assert.Equal(AnnexB.NalPps, AnnexB.NalType(nals[1]));
        var info = H264SpsRewriter.Parse(nals[0]);
        Assert.NotNull(info);
        // The SPS a tablet sees says it never has to hold a frame back.
        Assert.Equal(H264SpsRewriter.WithLowLatencyVui(nals[0]), nals[0]);
        Assert.Contains(list.Skip(1), f => !f.IsKeyframe);
        Assert.True(list.Select(f => f.PtsUs).SequenceEqual(list.Select(f => f.PtsUs).Order()), "frames come out in order");
        Assert.Single(configs.DistinctBy(c => Convert.ToHexString(c.Sps)));
        var stats = encoder.TakeStats();
        Assert.Equal(list.Count, stats.Frames);
    }
}
