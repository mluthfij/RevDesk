using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using TabMon.Core;

namespace TabMon.Host.Tests;

public sealed class AudioAndFeaturesTests
{
    private sealed class FakeAudioCapture : IAudioCapture
    {
        public event Action<string>? Stopped;
        private Action<byte[], int, int, int, bool>? _onPcm;
        public bool Started { get; private set; }
        public void Start(Action<byte[], int, int, int, bool> onPcm)
        {
            _onPcm = onPcm;
            Started = true;
        }
        public void EmitSine48kStereo(int frames = 960)
        {
            var bytes = new byte[frames * 2 * 4];
            for (var i = 0; i < frames; i++)
            {
                var v = (float)(Math.Sin(2 * Math.PI * 440 * i / 48_000) * 0.5);
                BinaryPrimitives.WriteSingleLittleEndian(bytes.AsSpan(i * 8), v);
                BinaryPrimitives.WriteSingleLittleEndian(bytes.AsSpan(i * 8 + 4), v);
            }
            _onPcm?.Invoke(bytes, bytes.Length, 48_000, 2, true);
        }
        public void TriggerStop(string reason) => Stopped?.Invoke(reason);
        public void Stop() => Started = false;
        public void Dispose() => Stop();
    }

    private sealed class FakeMicOutput : IMicOutput
    {
        public string DeviceName => "CABLE Input (Fake)";
        public bool IsRunning { get; private set; }
        public ConcurrentQueue<(uint Seq, int Samples)> Frames { get; } = new();
        public void Start() => IsRunning = true;
        public void Enqueue(short[] mono16kSamples, uint seq) => Frames.Enqueue((seq, mono16kSamples.Length));
        public void Stop() => IsRunning = false;
        public void Dispose() => Stop();
    }

    private sealed class AudioCapablePlatform : IHostPlatform
    {
        public string Name => "windows-fake";
        public bool InputPermitted => true;
        public bool CanCaptureScreen => true;
        public bool SupportsSystemAudio => true;
        public bool SupportsMicOutput => true;
        public HostInputFeatures ExtraInputFeatures => HostInputFeatures.WindowsHost;
        public FakeAudioCapture Audio { get; } = new();
        public FakeMicOutput Mic { get; } = new();
        public RecordingInjector Injector { get; } = new();
        public IVideoEncoder CreateEncoder(EncoderSettings settings, Action<EncodedFrame> onFrame) => new SyntheticEncoder(settings, onFrame);
        public IFrameSource? CreateScreenCapture(int width, int height, int fps) => new TestPatternSource(width, height, fps);
        public IAudioCapture? CreateAudioCapture() => Audio;
        public IMicOutput? CreateMicOutput(string? deviceId = null) => Mic;
        public IInputInjector CreateInputInjector(int videoWidth, int videoHeight) => Injector;
        public IServiceAdvertiser? CreateAdvertiser() => null;
        public void SetDisplayKeepAwake(bool keepAwake) { }
        public IDisposable? ConfigureVideoSocket(Socket socket, IPEndPoint destination) => null;
    }

    [Fact]
    public async Task HostAdvertisesWindowsFeatureAndStreamsAudioAndMic()
    {
        var platform = new AudioCapablePlatform();
        using var session = new HostSession(new HostConfiguration
        {
            Port = 0,
            Pin = "123456",
            ServiceName = "RevDesk Win Test",
            TestPattern = false,
            Advertise = false,
            SystemAudioEnabled = true,
            MicEnabled = true,
        }, platform);
        session.Start();

        await using var tablet = await FakeTablet.ConnectAsync(session.Port);
        var caps = ClientCapabilities.TouchInput | ClientCapabilities.Audio | ClientCapabilities.Microphone | ClientCapabilities.HardwareKeyboard;
        var reply = await tablet.HandshakeAsync("123456", new HelloPayload(0, 1280, 800, 30, 1500, TransportMode.Tcp, caps));
        Assert.Equal(ControlMessageType.AuthOk, reply.Type);
        var ok = AuthOkPayload.Decode(reply.Payload);
        Assert.Equal(InputState.Active, ok.InputState);
        Assert.Equal(AudioState.Off, ok.AudioState);

        var features = InputFeaturesPayload.Decode((await tablet.ExpectAsync(ControlMessageType.InputFeatures)).Payload);
        Assert.True(features.Features.HasFlag(HostInputFeatures.WindowsHost));
        Assert.True(features.Features.HasFlag(HostInputFeatures.HardwareKeyboard));
        Assert.True(features.Features.HasFlag(HostInputFeatures.SwipeTracking));

        var micReq = await tablet.ExpectAsync(ControlMessageType.MicRequest);
        Assert.Equal(new byte[] { 1 }, micReq.Payload);

        // Turn system audio on and verify a TCP audio frame arrives.
        await tablet.SendAsync(ControlMessageType.SetAudio, TogglePayload.Encode(true));
        Assert.Equal((byte)AudioState.Active, StatePayload.Decode((await tablet.ExpectAsync(ControlMessageType.AudioStatus)).Payload));
        Assert.True(platform.Audio.Started);
        platform.Audio.EmitSine48kStereo();
        var audioMsg = await tablet.ExpectAsync(ControlMessageType.TcpAudioFrame);
        var decodedAudio = ImaAdpcmCodec.DecodeFrame(audioMsg.Payload);
        Assert.Equal(AudioConstants.SamplesPerPacket, decodedAudio.Header.SampleCount);

        // Disable system audio dynamically from host.
        session.SetSystemAudioEnabled(false);
        Assert.Equal((byte)AudioState.Unavailable, StatePayload.Decode((await tablet.ExpectAsync(ControlMessageType.AudioStatus)).Payload));

        // Send a tablet microphone frame and verify it reaches the output device.
        var micEncoder = new MicFrameCodec.Encoder();
        var pcm = new short[MicFrameCodec.SamplesPerFrame];
        for (var i = 0; i < pcm.Length; i++) pcm[i] = (short)(i * 10);
        await tablet.SendAsync(ControlMessageType.MicFrame, micEncoder.Encode(1, pcm)!);
        await TestHost.EventuallyAsync(() => platform.Mic.Frames.Count, c => c > 0, "mic frame");
        Assert.True(platform.Mic.Frames.TryDequeue(out var gotMic));
        Assert.Equal((1u, MicFrameCodec.SamplesPerFrame), gotMic);
    }

    [Fact]
    public void PcmToAdpcmEncoderResamples44k1AndDownmixesSurround()
    {
        var encoder = new PcmToAdpcmEncoder();
        var frames = 4410; // 100 ms at 44.1 kHz
        var pcm = new byte[frames * 6 * 4]; // 5.1 float32
        for (var i = 0; i < frames; i++)
        {
            var v = (float)(Math.Sin(2 * Math.PI * 440 * i / 44_100) * 0.4);
            BinaryPrimitives.WriteSingleLittleEndian(pcm.AsSpan(i * 24), v);
            BinaryPrimitives.WriteSingleLittleEndian(pcm.AsSpan(i * 24 + 4), -v);
        }
        var packets = new List<byte[]>();
        encoder.Process(pcm, 44_100, 6, isFloat: true, packets.Add);
        Assert.InRange(packets.Count, 4, 5);
        Assert.Equal(AudioConstants.SamplesPerPacket, ImaAdpcmCodec.DecodeFrame(packets[0]).Header.SampleCount);
    }

    [Fact]
    public void MicJitterBufferPrefillsAndResamplesTo48k()
    {
        var jitter = new MicJitterBuffer();
        var outBuf = new float[960 * 2];
        var frame = new short[MicFrameCodec.SamplesPerFrame];
        Array.Fill(frame, (short)10_000);

        // Before prefill, outputs silence.
        jitter.Push(frame, 0);
        jitter.ReadFloat32(outBuf, 48_000, 2);
        Assert.All(outBuf, s => Assert.Equal(0f, s));

        // After 3 frames (60 ms), outputs non-zero resampled stereo audio.
        jitter.Push(frame, 1);
        jitter.Push(frame, 2);
        jitter.Push(frame, 3);
        jitter.ReadFloat32(outBuf, 48_000, 2);
        Assert.Contains(outBuf, s => s > 0.1f);
    }
}
