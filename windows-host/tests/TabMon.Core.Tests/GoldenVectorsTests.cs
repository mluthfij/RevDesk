using System.Text;
using System.Text.Json;
using TabMon.Core;

namespace TabMon.Core.Tests;

/// <summary>
/// Builds every value of testdata/protocol/golden-vectors.json from the same fixed inputs as the Mac
/// host's GoldenVectorsTests.swift and checks the C# port produces the very same bytes.
/// </summary>
public sealed class GoldenVectorsTests
{
    private static readonly byte[] Nonce = Enumerable.Range(0xA0, 32).Select(i => (byte)i).ToArray();
    private static readonly byte[] DeviceId = Enumerable.Range(0x00, 16).Select(i => (byte)i).ToArray();
    private static readonly byte[] HostId = Enumerable.Range(0xF0, 16).Select(i => (byte)i).ToArray();
    private const string Pin = "123456";
    private const string Passphrase = "kata sandi panjang";

    private static readonly Lazy<Dictionary<string, string>> Stored = new(() =>
    {
        var path = Path.Combine(AppContext.BaseDirectory, "golden-vectors.json");
        using var doc = JsonDocument.Parse(File.ReadAllText(path));
        return doc.RootElement.GetProperty("vectors").EnumerateObject().ToDictionary(p => p.Name, p => p.Value.GetString()!);
    });

    internal static byte[] Vector(string name) => Convert.FromHexString(Stored.Value[name]);

    private static string Hex(byte[] bytes) => Convert.ToHexStringLower(bytes);

    public static TheoryData<string> Names() => [.. BuildVectors().Keys.Order()];

    [Theory]
    [MemberData(nameof(Names))]
    public void EncodingMatchesTheMacHost(string name)
    {
        var built = BuildVectors();
        Assert.True(Stored.Value.ContainsKey(name), $"{name} missing from golden-vectors.json");
        Assert.Equal(Stored.Value[name], Hex(built[name]));
    }

    [Fact]
    public void EveryStoredVectorIsCovered()
    {
        var built = BuildVectors();
        Assert.Empty(Stored.Value.Keys.Except(built.Keys));
    }

    private static Dictionary<string, byte[]> BuildVectors()
    {
        var v = new Dictionary<string, byte[]>
        {
            // Framing.
            ["control_frame_ping"] = new ControlFrame(ControlMessageType.Ping, new PingPayload(0x0102_0304_0506_0708).Encode()).Encode(),
            ["control_frame_show_keyboard"] = new ControlFrame(ControlMessageType.ShowKeyboard).Encode(),
            ["control_frame_auth_fail_bad_pin"] = new ControlFrame(ControlMessageType.AuthFail, [(byte)AuthFailReason.BadPin]).Encode(),
        };

        // Handshake.
        const ClientCapabilities caps = ClientCapabilities.TouchInput | ClientCapabilities.Audio | ClientCapabilities.Pairing
            | ClientCapabilities.InputLock | ClientCapabilities.SwipeTracking | ClientCapabilities.HardwareKeyboard
            | ClientCapabilities.MouseRelative | ClientCapabilities.Microphone;
        var hello = new HelloPayload(50_123, 1_280, 800, 60, 2_500, TransportMode.Udp, caps);
        v["hello_base"] = hello.Encode();
        v["hello_full"] = [.. hello.Encode(), .. new HelloIdentity(DeviceId, "Tab Uji ✓").Encode(),
            (byte)(ClientCapabilitiesExt.Camera | ClientCapabilitiesExt.RemoteAccess | ClientCapabilitiesExt.Clipboard)];
        v["hello_v1_tcp_no_caps"] = new HelloPayload(0, 1_280, 800, 30, 1_000, TransportMode.Tcp).Encode()[..10];
        v["challenge_pairing"] = new PairingChallenge(Nonce, true, HostId).Encode();
        v["proof_pin"] = PairingCrypto.ComputeProof(Pin, Nonce);
        v["proof_passphrase"] = PairingCrypto.ComputeProof(Passphrase, Nonce);
        var deviceKey = DevicePairing.DeriveDeviceKey(Pin, Nonce, DeviceId, HostId);
        v["device_key"] = deviceKey;
        v["device_proof"] = DevicePairing.ComputeProof(deviceKey, Nonce);
        v["auth_ok_pairing"] = [.. new AuthOkPayload(0x1122_3344_5566_7788, 1_280, 800, 60, TransportMode.Udp, InputState.Active, AudioState.Off).Encode(),
            .. new AuthOkPairing(PairingStatus.NewlyPaired, HostId, "TabMon @ PC-Uji").Encode()];
        v["auth_ok_v1"] = new AuthOkPayload(1, 1_280, 800, 30, TransportMode.Tcp).Encode()[..14];
        v["input_features_all"] = new InputFeaturesPayload(HostInputFeatures.SwipeTracking | HostInputFeatures.HardwareKeyboard
            | HostInputFeatures.MouseRelative | HostInputFeatures.VideoAck).Encode();

        // Stream control.
        v["video_config"] = new VideoConfigPayload([0x67, 0x42, 0xC0, 0x1F], [0x68, 0xCE, 0x3C, 0x80]).Encode();
        v["request_idr"] = new RequestIdrPayload(0xDEAD_BEEF).Encode();
        v["update_params"] = new UpdateParamsPayload(30, 1_500).Encode();
        v["video_ack"] = new VideoAckPayload(0x0102_0304).Encode();
        v["input_status_dry_run"] = StatePayload.Encode((byte)InputState.DryRun);
        v["audio_status_active"] = StatePayload.Encode((byte)AudioState.Active);
        v["input_lock_status"] = new InputLockStatusPayload(InputLockState.LockedKeyboardOpen, InputLockReason.MacClicks).Encode();

        // Touch and keyboard input.
        v["input_pointer"] = new InputPointerPayload(PointerAction.DownDragHere, PointerButton.Right, 0x1234, 0xFEDC).Encode();
        v["input_scroll"] = new InputScrollPayload(ScrollPhase.Momentum, -1_234, 32_000, 100, 65_535).Encode();
        v["input_swipe"] = new InputSwipePayload(3, SwipeDirection.Left, 30_000, 40_000).Encode();
        v["input_swipe_track"] = new InputSwipeTrackPayload(SwipeTrackPhase.Ended, SwipeAxis.Horizontal, -20_000, 123_456, 1, 2).Encode();
        v["input_move_rel"] = new InputMoveRelPayload(-300, 299).Encode();
        v["input_text"] = new InputTextPayload("Halo ✓ 👋\n", SubmitEnter: true).Encode();
        v["input_key"] = new InputKeyPayload(SpecialKey.Escape).Encode();
        v["input_hardware_key"] = new InputHardwareKeyPayload(true, true, 126, HardwareKeyModifiers.Shift | HardwareKeyModifiers.Command).Encode();
        v["input_mouse_rel"] = new InputMouseRelPayload(-5, 7, MouseButtons.Left | MouseButtons.Back, -2, 1).Encode();
        v["set_audio_on"] = TogglePayload.Encode(true);
        v["set_input_lock_on"] = TogglePayload.Encode(true);

        // Video transport.
        byte[] frame = [0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00, 0x33];
        v["tcp_video_frame"] = TcpVideoFrameHeader.EncodeControlFrame(7, true, 123_456_789, frame);
        var big = Enumerable.Range(0, 2_500).Select(i => (byte)((i * 7) & 0xFF)).ToArray();
        var datagrams = PacketFragmenter.Fragment(big, 0x0102_0304_0506_0708, 42, 99, true);
        for (var i = 0; i < datagrams.Count; i++) v[$"udp_fragment_{i}"] = datagrams[i];

        // SPS rewrite: inputs come from the file (the constructed ones are built again here).
        foreach (var name in new[] { "videotoolbox", "x264_baseline", "x264_high" })
        {
            var sps = Vector($"sps_in_{name}");
            v[$"sps_in_{name}"] = sps;
            v[$"sps_out_{name}"] = H264SpsRewriter.WithLowLatencyVui(sps) ?? [];
        }
        var noVui = new BitWriter();
        noVui.U(8, 66); noVui.U(8, 0xC0); noVui.U(8, 40); noVui.Ue(0);
        noVui.Ue(0); noVui.Ue(2); noVui.Ue(1); noVui.U(1, 0);
        noVui.Ue(79); noVui.Ue(49); noVui.U(1, 1); noVui.U(1, 1); noVui.U(1, 0);
        noVui.U(1, 0);
        noVui.TrailingBits();
        var timing = new BitWriter();
        timing.U(8, 77); timing.U(8, 0x40); timing.U(8, 31); timing.Ue(0);
        timing.Ue(0); timing.Ue(0); timing.Ue(4); timing.Ue(2); timing.U(1, 0);
        timing.Ue(79); timing.Ue(44); timing.U(1, 1); timing.U(1, 1); timing.U(1, 0);
        timing.U(1, 1);
        timing.U(1, 0); timing.U(1, 0);
        timing.U(1, 1); timing.U(3, 5); timing.U(1, 0); timing.U(1, 1); timing.U(8, 1); timing.U(8, 1); timing.U(8, 1);
        timing.U(1, 0);
        timing.U(1, 1); timing.U(32, 1); timing.U(32, 120); timing.U(1, 1);
        timing.U(1, 0); timing.U(1, 0); timing.U(1, 0);
        timing.U(1, 0);
        timing.TrailingBits();
        foreach (var (name, rbsp) in new[] { ("constructed_no_vui", noVui.Bytes), ("constructed_vui_timing", timing.Bytes) })
        {
            byte[] sps = [0x67, .. H264Bitstream.AddEmulationPrevention(rbsp)];
            v[$"sps_in_{name}"] = sps;
            v[$"sps_out_{name}"] = H264SpsRewriter.WithLowLatencyVui(sps) ?? [];
        }

        // Pairing QR.
        var qr = QrPayload.FromRoutes([
            new QrPayload.Route(QrPayload.Mode.Lan, "192.168.1.42", 47_910),
            new QrPayload.Route(QrPayload.Mode.Usb, "127.0.0.1", 47_910),
            new QrPayload.Route(QrPayload.Mode.Wss, "wss://tabmon.example.workers.dev", 443),
        ], Passphrase);
        v["qr_uri_utf8"] = Encoding.UTF8.GetBytes(qr?.EncodeUri() ?? "");
        return v;
    }
}
