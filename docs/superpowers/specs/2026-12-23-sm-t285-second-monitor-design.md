# System Design: SM-T285 Wireless Second Monitor (macOS → Android)

Date: 2026-12-23
Status: Implemented (2026-12-24). Aberration of design below is listed in §9; if at odds, §9 is valid.
Device Target:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1, API 25), RAM 1.5 GB, screen **1280×800 (16:10)**, Wi-Fi **2.4 GHz only (`802.11 b/g/n`)**

---

## 1. Destination & Main Limitation

Making SM-T285 as **Extended Display** wireless (Wi-Fi LAN alone, unwired at daily use) for MacBook Pro M1 Pro with as low latency as possible that is realisticly accomplished above Wi-Fi 2.4 GHz.

**Technical & Reality Limits:**
- **Latency target:** **~25–60 ms** *motion-to-photon* on a clean 2.4 GHz network. Zero latency is physically impossible over Wi-Fi, so the design removes avoidable buffering, reordering, power saving and color conversion.
- **Display-only MVP:** Touch input (turning touch events into macOS mouse clicks) was initially omitted to keep the components minimal and avoid an Accessibility permission requirement. The control message format supports compatible extensions. Touch control was added later (see §10).
- **Network Environment:** Special **Private LAN Wi-Fi/trust** (not public Wi-Fi).
- **Toolchain verified on the host:**
  - `swiftc`: Apple Swift 6.4.4 (`arm64-apple-macosx27.2.0`)
  - Android SDK: `~/Library/Android/sdk` (`platforms/android-35`, `build-tools/34.0.0`, `platform-tools/adb`)
  OpenJDK 25.0.4.1; local cache Gradle: `gradle-8.10.2-bin`. while implementation of the Android build, selected one of the compatible paths (JDK 17/21 with Gradle/AGP, or toolchain CLI SDK `aapt2`/`javac`/`d8`/`zipalign`/`apksigner` directly with OpenJDK 25 ◯ decided explicitly while compiling the *implementation plan*).
- **Android API Target:** `minSdk = 23` (Keeps compatible with Android 6.0+ including LineageOS 14.1 API 25 and activates `KEY_OPERATING_RATE`), `compileSdk = 35`, `targetSdk = 35`.
- **Dependencies:** Zero (third-party library* heavy in Mac and APK to save RAM 1.5 GB and time*startup* fast.

---

## 2. High-level Architecture

```text
┌─────────────────────────────────────────────┐       Wi-Fi LAN (2.4 GHz)        ┌────────────────────────────────────────────┐
│         Mac Host (mac-host/, Swift)         │                                  │    Android Client (android-app/, Java)     │
│                                             │                                  │                                            │
│  CGVirtualDisplay (1280×800 @ 60 Hz)        │                                  │  NsdManager (_revdesk._tcp.) / Manual IP    │
│           │                                 │                                  │           │                                │
│  ScreenCaptureKit (SCStream, NV12, qDepth=1)│                                  │  ControlClient (TCP, TCP_NODELAY)          │
│           │ (zero-copy IOSurface)           │◄──── Pairing HMAC / IDR / HB ───►│   • PIN challenge-response                 │
│  VideoToolbox H.264 HW Encoder              │                                  │   • SPS/PPS, Negotiate, Stats, Fallback    │
│   • Baseline, 0 B-frames, RealTime          │                                  │                                            │
│   • MaxFrameDelayCount=0, DataRateLimits    │                                  │  UdpVideoReceiver (URGENT_DISPLAY thread)  │
│           │                                 │                                  │   • Pre-allocated buffer pool              │
│  UdpVideoSender (MTU ≤ 1200 B, DSCP EF) ────┼──── Video H.264 (UDP) ──────────►│   • No jitter buffer, drop stale frames    │
│  (Opsi fallback: TCP video stream)          │                                  │           │                                │
│                                             │                                  │  MediaCodec HW H.264 (KEY_OPERATING_RATE)  │
│  Bonjour Advertiser (_revdesk._tcp.)         │                                  │           │ (zero-copy)                    │
│  ControlServer (TCP, TCP_NODELAY)           │                                  │  SurfaceView (fullscreen immersive sticky) │
└─────────────────────────────────────────────┘                                  └────────────────────────────────────────────┘
```

### Target Directory Structure
```text
Tab as Second Monitor/
├── docs/superpowers/specs/
│   └── 2026-12-23-sm-t285-second-monitor-design.md
├── mac-host/                         # Swift Package (executable CLI)
│   ├── Package.swift
│   ├── Sources/RevDeskHost/
│   │   ├── main.swift                # Entrypoint CLI, argumen, lifecycle, graceful shutdown
│   │   ├── Protocol.swift            # Framing TCP/UDP, konstanta, HMAC-SHA256 pairing
│   │   ├── VirtualDisplayManager.swift # Wrapper Obj-C runtime CGVirtualDisplay
│   │   ├── ScreenCaptureService.swift  # SCStream NV12, queueDepth=1, showsCursor=true
│   │   ├── VideoEncoder.swift        # VideoToolbox H.264 low-latency encoder
│   │   ├── ControlServer.swift       # TCP listener, Bonjour, auth, IDR throttle, HB
│   │   ├── UdpVideoSender.swift      # Fragmentasi MTU 1200 B, DSCP EF, optional TCP fallback
│   │   └── HostSession.swift         # Orkestrasi display ↔ capture ↔ encoder ↔ network
│   └── Tests/RevDeskHostTests/
│       └── ProtocolTests.swift       # Unit test framing, fragmentasi, HMAC, IDR throttle
└── android-app/                      # Light android applications (Java, Pure Views)
    ├── AndroidManifest.xml
    ├── res/                          # Minimal layout, HUD overlay and fullscreen theme
    ├── src/main/java/com/revdesk/client/
    │   ├── Protocol.java             # Framing TCP/UDP, HMAC-SHA256, konstanta (sinkron Mac)
    │   ├── DiscoveryClient.java      # NsdManager (_revdesk._tcp.) + manual IP
    │   ├── ControlClient.java        # TCP handshake, heartbeat, IDR request, auto-reconnect
    │   ├── FrameReassembler.java     # Pre-allocated reassembly buffer & gap detection
    │   ├── UdpVideoReceiver.java     # Socket UDP low-delay, thread URGENT_DISPLAY
    │   ├── H264DecoderRenderer.java  # MediaCodec -> SurfaceView (zero-copy, immediate render)
    │   └── MainActivity.java         # Fullscreen sticky, WiFi lock, WakeLock, HUD setting
    └── src/test/java/com/revdesk/client/
        └── ProtocolAndReassemblerTest.java
```

---

## 3. Binary Protocol Specification (v1)

All multi-byte integers use **big-endian (network byte order)**.

### 3.1 Discovery
- Mac publishing Bonjour/ mDNS service:
  - Service type: `_revdesk._tcp.`
  - Port: TCP Control Port (default `47910`, changeable via CLI `--port`).
  - TXT record: `v=1`, `w=1280`, `h=800`, `name=<hostname>` (no PIN and no sensitive data).
- The Android uses `NsdManager` for auto-discovery, accompanied by a `IP:Port` manual input as a fallback if router activates multicast filtering/ AP isolation.

### 3.2 TCP Control Channel (`TCP_NODELAY = true`)
Format frame TCP:
```text
[magic: 2B = 0x54 0x4D ("TM")] [version: 1B = 0x01] [msgType: 1B] [length: 4B uint32] [payload: length B]
```
Maximum size limit `length`: `65536` byte (rejects larger frames to prevent uncontrolled memory allocation).

`msgType` list :
| Kode | Name | Direction | Payload |
|---|---|---|---|
| `0x01` | `HELLO` | Client → Host | `udpPort: uint16`, `reqWidth: uint16`, `reqHeight: uint16`, `reqFps: uint8`, `reqBitrateKbps: uint16`, `transportPref: uint8` (`0=UDP`, `1=TCP`) |
| `0x02` | `CHALLENGE` | Host → Client | `nonce: 32B` (CSPRNG per connection) |
| `0x03` | `AUTH_PROOF` | Client → Host | `hmac: 32B` (`HMAC-SHA256(key=UTF8(pin6digit), msg=nonce || "revdesk-v1")`) |
| `0x04` | `AUTH_OK` | Host → Client | `sessionId: uint64`, `actualWidth: uint16`, `actualHeight: uint16`, `actualFps: uint8`, `transportMode: uint8` (`0=UDP`, `1=TCP`) |
| `0x05` | `AUTH_FAIL` | Host → Client | `reasonCode: uint8` (`1=BAD_PIN`, `2=BAD_VERSION`, `3=BUSY`), then the connection is closed |
| `0x06` | `VIDEO_CONFIG` | Host → Client | `spsLen: uint16`, `sps: B[]`, `ppsLen: uint16`, `pps: B[]` (Annex-B orraw NAL without start code; selected **raw NAL without start code**, Android added `00 00 00 01` while memfeed to `MediaCodec` agar konsisten) |
| `0x07` | `REQUEST_IDR` | Client → Host | `lastGoodSeq: uint32` |
| `0x08` | `UPDATE_PARAMS` | Client → Host | `reqFps: uint8`, `reqBitrateKbps: uint16` (validasi server: fps ∈ {30, 60}, bitrate ∈ [1000, 6000] kbps) |
| `0x09` | `PING` | Two directions | `timestampMs: uint64` |
| `0x0A` | `PONG` | Two directions | `timestampMs: uint64` (to estimate RTT in HUD) |
| `0x0B` | `TCP_VIDEO_FRAME` | Host → Client | Only if `transportMode = TCP`: `frameSeq: uint32`, `flags: uint8` (`bit0=KEYFRAME`), `ptsUs: uint64`, `nalData: B[]` |
| `0x0C` | `DISCONNECT` | Two directions | Empty (clear debugging) |
| `0x0D` | `INPUT_POINTER` | Client → Host | `action: uint8` (`0=move`, `1=down`, `2=up`), `button: uint8` (`0=left`, `1=right`), `x: uint16`, `y: uint16` (0–65535 across each display axis), §10 |
| `0x0E` | `INPUT_SCROLL` | Client → Host | `phase: uint8` (`1=began`, `2=changed`, `3=ended`, `4=momentumBegan`, `5=momentum`, `6=momentumEnded`), `dx: int16`, `dy: int16` (finger moves in 1/65535 width/high, positive = right/down), `x: uint16`, `y: uint16` — §10 |
| `0x0F` | `INPUT_STATUS` | Host → Client | `inputState: uint8` (`0=unavailable`, `1=needsPermission`, `2=active`, `3=dryRun`), only to the client who asks for touch §10 |
| `0x10` | `INPUT_SWIPE` | Client → Host | `fingers: uint8` (`3`), `direction: uint8` (`1=up`, `2=down`, `3=left`, `4=right`), `x: uint16`, `y: uint16` (0–65535 across each display axis), §10 |
| `0x11` | `INPUT_MOVE_REL` | Client → Host | `dx: int16`, `dy: int16` (relative pointer motion in units of 1/65535 of the display width or height in Trackpad mode), §10 |
| `0x12` | `INPUT_TEXT` | Client → Host | `flags: uint8` (`bit0=submitEnter`), `len: uint16` (≤ 4096), `utf8: B[]` (staged text from virtual tablet keyboard) §10 |
| `0x13` | `INPUT_KEY` | Client → Host | `keyCode: uint8` (`1=Return`, `2=Backspace`, `3=Tab`, `4=Escape`) — §10 |
| `0x14` | `SHOW_KEYBOARD` | Host → Client | Empty; sent when the left click of the tablet focuses the editable text input column §10 |

Optional extension (§10). `HELLO` can carry `capabilities` in byte 11 (`bit0 = touch input`), and `AUTH_OK` can carry `inputState` in byte 15. Each side ignores unrecognized bytes and treats missing bytes as zero.

### 3.3 UDP Datagram Videos (List Line)
Maximum UDP total payload size: **1200 byte** (avoids IP fragmentation over 2.4 GHz Wi-Fi with a 1500-byte MTU).

Fixed headers: **28 byte**
```text
Offset  Size  Field
0       2     magic       (0x54 0x56 = "TV")
2       1     version     (0x01)
3       1     flags       (bit0 = KEYFRAME, bit1 = END_OF_FRAME)
4 8 sessionId (uint64 — match AUTH_OK ; drop if it does not match)
12 4 frameSeq (uint32 — up +1 every video frame)
16      2     fragIdx     (uint16 — indeks fragment 0..fragCount-1)
18 2 fragCount (uint16 — total fragment for this frame)
20 8 ptsUs (uint64 — timestamp capture in microseconds)
28      N     payload     (maks 1172 byte, potongan raw Annex-B frame: 00 00 00 01 + NAL)
```
The whole frame payload format before it was broken: H.264 **Annex-B** (`00 00 00 01` + NAL unit). On every *keyframe* (IDR), Host includes SPS and PPS right before NAL IDR so that the decoder can recover instantly without waiting for TCP messages.

**Aturan Drop & Zero-Jitter-Buffer (Client):**
- If `frameSeq < lastSubmittedSeq`, remove the datagram.
- If `frameSeq > currentAssemblySeq` temporary previous frame is incomplete:
  - Remove the previous frame (do not wait for the late package).
  - Take down the gap and send `REQUEST_IDR` via TCP (throttle minimal **150 ms**).
  - Start building a new frame only if it's an `KEYFRAME`, or save temporarily in *awaitingKeyframe = false* mode until error is detected (strategy: after frame gap, activate flag `awaitingKeyframe = true` until receiving `KEYFRAME` it's intact so it doesn't come up with a broken artifact.
- Completely assembled frame goes directly to `MediaCodec` without lined up.

---

## 4. Pipeline Ultra-Low Latency

### 4.1 MacBook Pro M1 Pro (`mac-host/`)
- **Virtual Display:** `CGVirtualDisplayDescriptor` & `CGVirtualDisplaySettings` (runtime Objective-C dynamic, with message fallback error clear if class/selector changes in the next version of macOS). Single non-HIDPI mode **1280×800 @ 60 Hz** (short 1:1 on the physical panel of SM-T285 and cut pixel 4× instead of HiDPI).
- **Capture (`ScreenCaptureKit`):**
  - `SCStreamConfiguration.width = 1280`, `height = 800`
  - `pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (NV12 native encoder)
  - `queueDepth = 1`
  - `showsCursor = true`
  - `minimumFrameInterval = CMTime(value: 1, timescale: targetFps)` (`60` or `30`)
  - `CMSampleBuffer.imageBuffer` sent directly to `VTCompressionSessionEncodeFrame` (*zero-copy* `IOSurface`).
- **Encoder (`VideoToolbox`):**
  - Codec: `kCMVideoCodecType_H264`
  - `kVTCompressionPropertyKey_RealTime = true`
  - `kVTCompressionPropertyKey_AllowFrameReordering = false` (0 B-frames)
  - `kVTCompressionPropertyKey_MaxFrameDelayCount = 0`
  - `kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality = true`
  - `kVTCompressionPropertyKey_ProfileLevel = kVTProfileLevel_H264_Baseline_AutoLevel`
  - `kVTCompressionPropertyKey_AverageBitRate`: default **2,500,000 bps** (presets: 1.5 / 2.5 / 4.0 Mbps, safe range: 1.0–6.0 Mbps).
  - `kVTCompressionPropertyKey_DataRateLimits` : `[bytesPerSec * 1.25, 1.0]` to withstand *bitrate burst* trigger *bufferbloat* Wi-Fi 2.4 GHz
  - `kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration = 2.0` (yframe period 2 seconds if the network is unstable, besides on-demand IDR)
  - `kVTEncodeFrameOptionKey_ForceKeyFrame` on first frame after auth and each `REQUEST_IDR` (throttled to one request per 150 ms).
- **UDP Socket:** `IP_TOS = 0xB8` (DSCP EF) And `SO_SNDBUF = 131072` (128 KB, not stacking old frames).
- **Grace Period:** Ketika client disconnect, `CGVirtualDisplay` arrested **15 seconds.** (configurable `--grace-seconds`) before releasing so that the Mac window position does not move when Wi-Fi blinks.

### 4.2 SM-T285 (`android-app/`)
- **Display:** `SurfaceView` fullscreen with mode *immersive sticky* (`SYSTEM_UI_FLAG_IMMERSIVE_STICKY | FULLSCREEN | HIDE_NAVIGATION`) so it's got a full canvas of 1280×800 without an additional lag compositer that belongs to `TextureView`.
- **Power & Wi-Fi:**
  - `WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON` during live streaming.
  - `WifiManager.WifiLock(WIFI_MODE_FULL_HIGH_PERF, "RevDesk:StreamLock")` during active session (off at `onPause`/`onDestroy` so the battery doesn't leak).
- **Network Thread:**
  - `Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)`
  - `DatagramSocket` with `setReceiveBufferSize(262144)` (256 KB) and pre-allocated* array byte + slot buffer reassembly (max 2 slots active: *assembling* & *ready*, zero allocation per package to avoid GC pause in RAM 1.5 GB).
- **Decoder (`MediaCodec`):**
  - Look for a hardware decoder for `video/avc` first (pass `MediaCodecList`, priority codec non-`OMX.google.*`); fallback software only if hardware is not available, while alert indicators at HUD.
  - Configuration `MediaFormat` :
    - `KEY_MIME = "video/avc"`, `width = 1280`, `height = 800`
    - `KEY_PRIORITY = 0` (realtime)
    - `KEY_OPERATING_RATE = Short.MAX_VALUE` (API 23+; mencegah decoder *clock down*)
    - `csd-0` = SPS (Annex-B), `csd-1` = PPS (Annex-B)
  - Render directly to `Surface` (`mediaCodec.configure(format, surface, null, 0)`).
  - Drain loop output segera: `dequeueOutputBuffer(info, 0)` → `releaseOutputBuffer(outIdx, true)` (if more than 1 output frame is available at the same time, render only the latest and `releaseOutputBuffer(oldIdx, false)` for obsolete frames).
- **HUD Minimum Control (hidden Default):**
  - Knock twice (*double-tap*) or small transparent buttons at angle showing overlay panes: connection status, mode (UDP/TCP), FPS actual, RTT ping (ms), *drop count*, preset bitrate (`1.5` / `2.5` / `4.0` Mbps), FPS options (`30` / `60`), and the Disconnect key.
  - *Single-screen connect UI* not currently connected: Mac list detected (Bonjour), form manual `IP:Port`, a 6-digit PIN column (while remembered in session memory; not saved *plaintext* cross-section), and mode options `UDP (Low Latency)` / `TCP Fallback`.

---

## 5. Security & Privacy

- **Pairing PIN 6 Digit:** Generated randomly using `SecRandomCopyBytes` every time. `mac-host` run and printed to Mac terminal.
- **Anti-Eavesdropping PIN:** Authentication uses `HMAC-SHA256` challenge-response with `nonce` random 32 bytes per connection. PIN was never sent *plaintext* on the network.
- **Rate-Limit Percobaan Auth:** Maximum 5 failed per source per IP in 60 seconds before IP cooldown 30 seconds (prevent (bute force* PIN 6 digits on LAN).
- **Session Binding:** Each UDP datagram verified against `sessionId` 64-bit active session and IP sender; unrecognized package removed secretly.
- **Video payload encryption trade-off:** UDP video is unencrypted to avoid the CPU overhead of software AES-GCM on the ARMv7 SM-T285 (~2–5 ms/frame). Use this mode only on trusted private Wi-Fi. The `mac-host` CLI prints a short warning on startup.
- **Input Validation:** All TCP/UDP frames are validated length, `magic`, `version`, resolution/FPS/bitrate limit, and no dynamic array allocation of unbounded header values.
- **Logging:** Just note technical numeric status events and metrics (`fps`, `bitrate`, `dropCount`, `rttMs`). Not recording PIN (except startup display to user), screen content, or personal data.

---

## 6. Penanganan Error & Edge Cases

| Condition | Expected Behaviors |
|---|---|
| Permission *Screen Recording* macOS not yet active | `mac-host` stop net with step messages opening *System Settings → Privacy & Security → Screen Recording*. |
| `CGVirtualDisplay` unavailable / failed created | `mac-host` prints a specific error (class/selector which failed) and exits with non-zero code. |
| missing UDP package in Wi-Fi 2.4 GHz | Client drop frame tak lengkap, set `awaitingKeyframe = true`, send `REQUEST_IDR` (throttle 150 ms), recovered at the next I-frame. |
| Router blocks UDP between clients | User can choose `TCP Fallback` on the Android connection screen; `ControlServer` sending `TCP_VIDEO_FRAME` via TCP `TCP_NODELAY` with policy *drop old frame* before sending. |
| Wi-Fi broke up for a second. Mac sleep. | Android print status *Reconnecting...* with backoff `1s → 2s → 4s` (stopped at 4s); Mac held back virtual display 15 seconds before releasing it. |
| SM-T285 hardware decoder rejected 60 fps | Automatic android fallback calling `UPDATE_PARAMS(reqFps=30)` and display `30 fps (fallback)` in the HUD. |
| `Surface` destroyed during rotation / app to background | Stop decoder & release `WifiLock` safely; when `onResume`, re-create decoder & send `REQUEST_IDR`. |
| Two tablets trying to connect together | MVP supports 1 active client; second client receives `AUTH_FAIL(BUSY)` without interrupting an active session. |

---

## 7 Strategy Verification & Testing

1. **Unit Test — `mac-host` (`swift test`):**
   - Encode/decode header TCP & UDP (round-trip, endianness, invalid magic, oversized length).
   - Fragment & boundary check right at 1172 bytes, 1 byte, and the payload is empty.
   - HMAC-SHA256 piering (PIN is right, PIN is wrong, no different, rate-limit 5 trials).
   - Throttling `REQUEST_IDR` (min 150 ms).
2. **Unit Test — `android-app` (JUnit):**
   - Parser/builder byte-per-byte protocol is consistent with the same test vector as Swift.
   - `FrameReassembler`: random fragment assembly (*out-of-order*), obsolete frame drop, gap detection → trigger `needsIdr` & `awaitingKeyframe`The recovery after keyframe is intact.
   - Test allocation/capacity buffer when package corrupt or `fragCount` exceeds limit (anti-OM).
3. **Integration / Loopback Test on the Mac:**
   - Run. `mac-host` local, perform a handhake authentication with client test, make sure `VIDEO_CONFIG` (SPS/PPS), H.264 Annex-B stream, and `REQUEST_IDR` stable running, and verifying `CGVirtualDisplay` appears on *System Settings → Displays* and is missing clean when `SIGINT`/`SIGTERM`.
4. **On-device test on the SM-T285 (LineageOS 14.1.1):**
   - Install APK via `adb` (only for initial installation; daily use **full Wi-Fi**).
   - Verify Bonjour and IP manual.
   - **Latency test *Glass-to-Glass*:** open (frame counter / stopwatch* milliseconds on the virtual Mac screen, the Mac + tablet screen photo together to measure the actual difference (target ~25–60 ms at 2.4 GHz near AP).
   - **30 Minute Stability Test:** playback of text cursor & scroll motion, monitoring tablet temperature, RAM usage, *drop count*, and disabling Wi-Fi tablets to make sure auto-reconnect is running smoothly.
   - **User End Review:** visual verification directly at SM-T285 (text sharpness 1280×800, latency comfort, and reconnect stability).

---

## 8. A Known Risk
- **`CGVirtualDisplay` private API:** could change in future macOS updates. `VirtualDisplayManager.swift` to be easily adjusted without touching the capture/encoder/link.
- **Wi-Fi 2.4 GHz quality:** in a room with many routers/Btooth 2.4 GHz, jitter can go up over 60 ms. The mitigation provided: preset bitrate `1.5 Mbps`, option `30 fps`, and the TCP fallback if the UDP many drop.
- **Kompatibilitas hardware codec LineageOS 14.1 SM-T285:** multiple custom build Exynos/Spreadtrum/Snapdragon 410 has quirk on `MediaCodec` (e.g. Annex-B. needs start code on `csd-0`/`csd-1` or 30 fps limit at 1280×800). Mitigation: use **H.264 Baseline**, include SPS+PS inline on each keyframe, as well as auto-fallback 60 → 30 fps.

---

## 9. Note Implementation & Misdirection of Design (2026-12-24)

All items below are implemented, tested (`swift test` 43 test, `android-app/test.sh`
23 + 5 test) and tried in the original SM-T285.

### 9.1 Mac host

| Start design | Implementation | Reason |
|---|---|---|
| `queueDepth = 1` | `queueDepth = 4` | `queueDepth` is the size of the pool surface, not the send line. With 1, ScreenCatureKit is out of surface (one is held for refinement, one is encoded, one is rendered). Frame remains directly encoded without queued. |
| Profil Baseline | **Constrained Baseline** (fallback Baseline) + `EnableLowLatencyRateControl` + `ReferenceBufferCount = 1` | Rate control low-latency Apple Silicon maintains steady frame size; 1 ref frame shrinks DPB. |
| — | Rewritten SPS: VUI `max_num_reorder_frames = 0`, `max_dec_frame_buffering = max(1, refs)` | The indication that the decoder doesn't hold the frame. SM-T285 decoders hold 1 frame (see 9.3). |
| Periodic keyframe 2 seconds | 10 seconds + IDR on-demand (throttle 150 ms) | A large 1280x800 Keyframe (~50 -100 KB) and triggers a spike in 2.4 GHz Wi-Fi. `REQUEST_IDR`. |
| No color specified | BT.601 (potature matrix and same VUI tag) | Matches the assumption the default decoder of the old Android, so the color doesn't shift. |
| Grace period 15 seconds. | Default: virtual screen live as long as host runs (`--grace-seconds N` stay there) | macOS 27 holds each new screen in `.noChoiceMade` until the user chooses the Extend/mirror. Re-creating and recreating the screen will bring up that question again and move the window. |
| Non-HIDPI single mode | Default non-HiDPI; `--hidpi` opsional | Text is bigger for the needy. |
| TXT `name=<hostname>` | TXT `v`, `w`, `h`; name is in service name `RevDesk @ <Mac name>` | Service name has already appeared on tablet list. |
| — | Refined idle: after 120 ms of silence, the last frame was redecoded up to 4 times (60 ms apart) | Sharpens the text in motion. |
| — | **Repeat the last frame** (`flushRepeats = 2`, ~1.25 frame intervals after the last change and once after each refinement) | The SM-T285 decoder outputs frame N when frame N+1 arrives. Otherwise the last update (keystroke, cursor position, or recovery keyframe) waits for a refinement ~120 ms later. Measured delay dropped from ~106 ms to ~20–40 ms. |
| — | Power assertion `PreventUserIdleDisplaySleep` during streaming | Mac screens don't sleep as long as tablets show them. |
| Second client is always BUSY | BUSY only if the tablet is active comes from another IP and communicates in the last 4 seconds; the same IP may directly take over | Reconnect the same tablet after the blinking Wi-Fi doesn't have to wait for the timeout. |
| — | After sending failed, P-frame was not sent until the next IDR | The tablet can't decode P-frame without reference anyway, so bandwidth is diverted to keyframe. |
| — | `--test-pattern`: synthetic patterns without virtual screens and without screen recordings | Testing Wi-Fi, decoder and latency without Screen Recording permission, without Extend questions, and without the contents of the screen exiting the Mac. |
| — | Local Network Warning | macOS 27 block `sendto` UDP with `EHOSTUNREACH` if the host launcher application does not have Local Network (TCP and Bonjour running). Hosts write repair steps once per session. |
| — | AWDL tip in the banner | AWDL triggers a periodic Wi-Fi pause (RTT measured to ~118 ms). |
| — | Diagnostic options `--probe-display`, `--selftest-encode` | Testing virtual screens and encoders separately. |

### 9.2 Protocol

| Start design | Implementation | Reason |
|---|---|---|
| `length` capped at 65,536 for all TCP messages | `TCP_VIDEO_FRAME` is capped at `13 + maxFrameBytes` (= 1,200,141). The other messages remain capped at 65,536. | A TCP keyframe can exceed 64 KB. `maxFrameBytes` is 1024 fragments × 1172 B, the same as the UDP limit. |
| `AUTH_FAIL` 1–3 | Plus `4 = RATE_LIMITED` | The tablet can distinguish the wrong PIN from the IP that's down. |
| Heartbeat not specified | PING every 1 second, the link is considered dead after 4 seconds without data | RTT in the HUD is responding and breaking up quickly detected. |

### 9.3 Android Applications

| Start design | Implementation | Reason |
|---|---|---|
| Build Gradle/AGP or CLI | CLI SDK: `aapt2` → `javac --release 8` → **D8 9.x from `cmdline-tools/latest`** → `zipalign` → `apksigner` | D8 8.2 from build-tools 34 crash (NPE) on the attribute `MethodParameters` javac 21+. |
| Ikon vector | PNG mipmap (`tools/make_icons.py`) | Launcher API 25 failed to create badged icon of vector. |
| TCP fallback is only a manual option | Manual options + **automatic**: `VIDEO_CONFIG` received but no UDP byte in 3 seconds → reconnect via TCP | Dealing with UDP block (Local Network macOS, router) without user interference. |
| `releaseOutputBuffer(idx, true)` | `releaseOutputBuffer(idx, System.nanoTime())`, only the latest output | Same rendering immediately; obsolete frame unrendered. |
| — | HUD add `decode … ms (tahan N)` and write HUD lines to logcats every 5 seconds (`adb logcat -s RevDesk`) | Different decoders that hold frames from slow; make long tests easier. |
| — | Fallback 60 → 30 fps automatic when 3 full decoders input in 5 seconds, or if decoder reports 60 fps unsupported | In accordance with §6, with concrete criteria. |

**Device findings (SM-T285, `OMX.sprd.h264.decoder`):**
- Probe `android-app/tools/decoder-probe.sh` (1 frame per step) shows the N frame just coming out after the N+1 frame comes in, ~35–60 ms later in ByteBuffer mode.
- That result is not changed by `level_idc` (3.0, 3.1, 4.0), by VUI `max_dec_frame_buffering = 1`, nor by stream x264 with POC type 2.
- During a continuous 60 fps in the Surface, time is line-to-out ~44-49 ms (`tahan` ~3.5).
As a result, target ~25–60 ms *motion-to-photon* in §1 is not reached with this decoder. Realistic estimate (glass-to-glass* is ~70–110 ms, depending on Wi-Fi; needs to be confirmed by stopwatch test (README, Checklist).

## 10 Touch Control (2026-12-24, branch `feat/touch-input`)

Touch screen SM-T285 controls Mac like a mouse: knock = click, knock twice = double click, touch-shift = drag, hold or knock two fingers = right click, slide two fingers = scroll that follow fingers with momentum, tap three fingers = HUD (local).

**Partition work.**
- **Tablet** (`TouchGestures.java`, pure Java tested on the desktop) recognizes movement, because that's where the touch is known with precision, and it only sends a click when the finger is lifted and it only starts to drag after the touch slope is passed, so the second finger doesn't leave its stray click.
- **Host** (`InputInjector.swift`) execute only commands:
  - `CGEvent` mouse with `mouseEventClickState` ; host click count using `NSEvent.doubleClickInterval` and distance 24 pt (`ClickCounter` );
  - scroll pixel continuum with `scrollPhase` / `momentumPhase` like trackpad;
  - `localEventsSuppressionInterval = 0`, so that the Mac trackpad is unlocked 0.25 seconds after each event.
- Position mapped to `CGDisplayBounds` virtual screen. In mirror mode, the position is mapped to the reflected screen.

**Negotiations and compatibility.**
- Tablet requests touch via bit `capabilities` at `HELLO`.
- Host answers `inputState` at `AUTH_OK` :
  - `unavailable` if `--no-input` or tablet does not ask;
  - `dryRun` if `--test-pattern`: touch is only recorded in log;
  - `needsPermission` without Accessibility;
  - `active` if all conditions are met.
- If permission is given on run hosts, hosts (who check every second) send `INPUT_STATUS active` without reconnecting.
- The old host ignored byte capabilitys and didn't send `inputState`, so the new tablet considered it `unavailable`. Knock twice still opens the HUD.
- The old tablet doesn't send capabilities, so the new host never sends `INPUT_STATUS` to him.

**Latency.**
- Touches using existing TCP_NODEPLAY lines, a 14-to17 byte per sample message.
- `View.requestUnbufferedDispatch` shuts down the batching and resampling the Android touch to vsync. Without it there is an extra to 16 ms, and the final position of the drag is extrapolated some pixels through the fingers.

**Permission and security.**
- Posting event requires Accessibility permission for host launcher applications. Host requests one per walk via `CGRequestPostEventAccess()`.
- Touch command received only after authentication and only from client requested it.
- The constant threat is the same as the video: the canal is unencrypted, and the 6-digit PIN can be predicted offline from the bugged handshake. The result is now greater ( Mac control), so README recommends `--no-input` on an untrusted network.
- Next possible improvements: key exchange (e.g. ECDH + PIN as PAKE) and control channel encryption.

**Verify.**
- Unit test:
  - `swift test`: 53 tests, including `ClickCounter`, `InputMapping` and vector along load input;
  - `android-app/test.sh` : 24 + 6 + 19 Tests, including touch-negotiating loopbacks and 19 motion scenarios (momentum, pinch, finger raised, cancel, and no drift round).
- In SM-T285, against host `--test-pattern` (dry run), via `adb shell input` and `tools/touch-probe.sh` :
  - coordinates exactly 1:1;
  - Tap, double click (`second click`), drag, long press, two-finger tap (right-click at center), scroll (just 300 pt), flick with momentum, and pinch (no action);
  - A three-finger tap opens and closes HUD;
  - New tablets against old hosts: road screen, `touch: not supported by host`, and knock twice keep the HUD open.
- Checked: `NSEvent(cgEvent:)` reading `wheel1 = +dy` as `scrollingDeltaY` positive (contents down fingers), with the correct phase.
**Swipe three fingers (2026-12-24).**
- The tablet recognizes a three-finger swipe at a threshold of `max(3 * touchSlop, 40 dp)` on the dominant axis. It sends `INPUT_SWIPE` once per gesture and switches to `IGNORING` so lifting the fingers does not toggle the HUD. `toggleHud()` still requires a stationary three-finger tap.
- Host (`InputInjector.swift`) move the cursor to the destination screen (for Mission Control / Spaces to activate in RevDesk display) and then send standard MacOS shortcut via `CGEvent` with sources `.hidSystemState` (`kVK_Control` pressed apart as its own event + arrow key with `[.maskControl, .maskNumericPad, .maskSecondaryFn]`):
  - → `Ctrl+↑` (`126`, Mission Control);
  - under → `Ctrl+↓` (`125`, App Exposé);
  - left → `Ctrl+→` (`124`, right space → trackpad Mac);
  - Right → `Ctrl+←` (`123`, Space left).
- Note: Shortcut mapping assumes *System Settings → Keyboard Shortcuts → Mission Control* default active (`32`, `33`, `79`, `81`).

**Trackpad Mode relative vs Touch Mode (2026-12-24).**
- Tablets provide two exchangeable modes directly from the button. **Mode: Trackpad / Mode: Touch** at HUD (knock 3 fingers), default **Trackpad**.
- In. **Mode Trackpad**, touch 1 finger does not jump cursor: `MSG_INPUT_MOVE_REL (0x11)` moving relative cursor (`scale 1.25×`, free to cross all online display and then clamp to the nearest display); click and scroll using `POINTER_DOWN_HERE (3)` / `POINTER_UP_HERE (4)` and `SCROLL_BEGAN_AT_CURSOR (7)` at the current macOS cursor; *tap-then-drag* (gap of up to 280 ms) holds the left button for drag windows or text blocks.
- In. **Touch Mode**, previous absolute behavior remains intact without change.

**Keyboard virtual tablet (2026-12-24).**
- Compose bar floated over soft keyboard Android (`Dialog` bottom-gravity `ADJUST_RESIZE` without dim + `FLAG_NOT_TOUCH_MODAL`, temporary `MainActivity` using `SOFT_INPUT_ADJUST_NOTHING` order `SurfaceView` unsize/shifted on Android 7.1. `IMMERSIVE_STICKY`), open from the button `⌨` in the lower right corner and can be activated/disabled from HUD tap 3 fingers as well as dial panes.
- Typed text & previewd first on tablet, then sent via `INPUT_TEXT (0x12)` when user presses **Send** (`kbdInput` immediately blanked and never logged nor saved to disk). Host split Unicode to chunk 16 UTF-16 units (safe for emoji/surrogate pair) and changed `\r\n`/`\n` be an event `Return`Button. `↵` / `⌫` using `INPUT_KEY (0x13)`.
- After the left click of the tablet (not drag), the host waits 90 ms and checks the focus element AX metadata (`AXRole`, `AXSubrole`, `AXEnabled`, `AXEditableAncestor` — Without reading `kAXValueAttribute`). If elements can be edited, hosts send `SHOW_KEYBOARD (0x14)` so *compose bar* opens automatically when keyboard mode is active; keys `⌨` remains available for canva-based inputs that do not expose AX metadata.
