# System Design: System Streaming Audio Wireless RevDesk (macOS → SM-T285)

Date: 2026-12-24
Status: Implemented (2026-12-24), awaiting user-end device test
Relation: Equipment [2026-12-23-sm-t285-second-msign.md] [2026-12-23-sm-t285-second-monitor.md]
Device Target:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1.2, API 25), RAM 1.5 GB, Wi-Fi **2.4 GHz only (`802.11 b/g/n`)**

---

## 1. Destination, Product & Limitation Decision

Adding mode for the ***Aaudio system MacBook ** to be heard on speaker/headphone tablet ** RevDesk ** via the same Wi-Fi LAN, with low latency and could be enabled or disabled at any time.

**Approved decision:**
- **Audio source:** `ScreenCaptureKit` macOS default (`capturesAudio = true`, `excludesCurrentProcessAudio = true`). Do not need virtual drivers (like BlackHole) and **mac speakers still turn on** (User shrinks/mute Mac volume manually if you don't want a double sound)
- **Audio scope:** The entire Mac system audio system, because macOS does not separate audio routings per virtual screen.
- **Active/disabled control:** From **tablets only** (checkbox on dial panel + key on HUD 3 finger). Mac host is always ready to capture and send audio when the tablet asks for it, and immediately stop the audio capture when the tablet turns it off.
- **Kondisi awal (default):** **Die**, stored in `SharedPreferences` tablet so that the user does not send audio without encryption or eat a bandwidth Wi-Fi 2.4 GHz accidentally.
- **Codec:** **4-bit IMA-ADPCM, 48 kHz stereo** (~384–396 kbps). AAC-LC would be more complex, require a separate audio `MediaCodec` and add 40–80 ms of latency. Raw PCM at 1.54 Mbps would be too costly over 2.4 GHz Wi-Fi.
- **external dependency zero** in Mac or Android, and it doesn't require permission. `RECORD_AUDIO` on Android.

**Security limit & privacy:**
- Just like video, touch, and keyboard text, audio packages were sent **no encryption** in local Wi-Fi. Used only on reliable home networks; security alerts on dial panels are updated to mention audio.
- Host and client log must not record audio samples contents.

---

## 2. Architecture & Data Path

```text
Mac Host (mac-host/)                                    Wi-Fi 2.4 GHz        Android Client (android-app/)
────────────────────                                    ─────────────        ─────────────────────────────
ScreenCaptureService                                                         UdpVideoReceiver (demux magic)
  SCStream (.audio → serial audioQueue)                                        • "TV" → FrameReassembler (video)
        │ (Float32 planar / Float32 / Int16)                                   • "TA" → AudioPlayer (non-blocking)
        ▼                                                                           │
AudioEncoder (RevDeskHostLib) or TCP fallback:
  • Convert to Int16 stereo 48 kHz                                                 │  ControlClient → AudioPlayer
  • Chunk remains 960 frame (20 ms)
  • Skip total silent chunk (all samples == 0) Bounded drop-oldest queue
        │                                                                      (max. 6 packets = 120 ms)
        ▼                                                                           │
ImaAdpcmCodec (pure Swift in RevDeskCore)                                                   ▼
  • Encode self-contained packet (978 B payload)                             ImaAdpcmDecoder (pure Java)
        │                                                                           │
        — UDP (private): UdpVideoSender ("TA" + header, 990 B, —
        │    1x non-blocking sendto, DSCP EF 0xB8) ─────────────────────────► AudioTrack (MODE_STREAM,
        TCP (backup): ControlServer (MSG_TCP_AUDIO_FRAME, 48 kHz, stereo, 16-bit PCM,
             inflight limit 96 KB + 16 KB) THREAD_PRIORITY_URGENT_AUDIO )
```

### Components & Responsibility

| Component | Location | Role |
|---|---|---|
| `ImaAdpcmCodec` + audio protocol type | `mac-host/Sources/RevDeskCore/Protocol.swift` and `ImaAdpcmCodec.swift` | Encode/decode pure 4-bit IMA-ADPCM, UDP packet header `"TA"` & `AudioFrame`, strict constants and validation (testables without capture/sockets). |
| `AudioEncoder` | `mac-host/Sources/RevDeskHostLib/AudioEncoder.swift` | Reading `CMSampleBuffer` audio from `ScreenCaptureKit` (reading `AudioStreamBasicDescription`: support Float32 non-interleaved planar, Float32 interleaved, and Int16 interleaved), gathering precise `960` sample frames per channel (`20 ms` on `48 kHz`), past the chunk that the entire sample is worth `0` (digital silence), then call `ImaAdpcmCodec.encode`. |
| `ScreenCaptureService` | `mac-host/Sources/RevDeskHostLib/ScreenCaptureService.swift` | Adding `audioQueue` serial separated (`qos: .userInteractive`), properti `capturesAudio`, and method `setAudioEnabled(_:)`Set up. `config.sampleRate = 48_000`, `config.channelCount = 2`, `config.excludesCurrentProcessAudio = true`. |
| `UdpVideoSender` | `mac-host/Sources/RevDeskHostLib/UdpVideoSender.swift` | Adding `sendAudio(datagram:)` jump to the same BSD socket (DSCP EF `0xB8`, the same UDP port tablet). `1x sendto()` non-blocking without retry loop so that audio never hold the video thread or line the driver. |
| `ControlServer` | `mac-host/Sources/RevDeskHostLib/ControlServer.swift` | Deal `MSG_SET_AUDIO`, send `MSG_AUDIO_STATUS`, and provides `sendTcpAudioFrame(...)` by inflight limit `maxTcpAudioInflightBytes = maxTcpInflightBytes + 16_384` (112 KB) so that video keyframe doesn't shut down audio immediately but TCP lines remain limited. |
| `HostSession` | `mac-host/Sources/RevDeskHostLib/HostSession.swift` | Save status `audioRequested` per client session (reset to `false` on new/broken session), turning on/disables audio capture in `ScreenCaptureService`, keep `audioSeq`, and belonged the package to `UdpVideoSender` or `ControlServer`. |
| `ImaAdpcmDecoder` | `android-app/src/main/java/com/revdesk/client/ImaAdpcmDecoder.java` | Pure 4-bit Java IMA-ADPCM decoder (without import `android.*`), writing 16-bit PCM stereo to buffer `short[]` which is reused. |
| `AudioPlayer` | `android-app/src/main/java/com/revdesk/client/AudioPlayer.java` | Restricted ring/FIFO line **6 packages (120 ms)** which removes the oldest packages at full (non-blocking on `enqueue`), thread `revdesk-audio` (`Process.THREAD_PRIORITY_URGENT_AUDIO`), *jitter buffer* awal **2 packages (40 ms)** on start or after silence/underrun pause, then write to `AudioTrack` (`USAGE_MEDIA` / `CONTENT_TYPE_MUSIC`, `48 kHz`, `CHANNEL_OUT_STEREO`, `ENCODING_PCM_16BIT`, `MODE_STREAM`, buffer size `max(minBufferSize, 4 * 960 * 4)` byte). |
| `UdpVideoReceiver` | `android-app/src/main/java/com/revdesk/client/UdpVideoReceiver.java` | Checking the first 2 bytes per datagram: `"TV"` stay to `FrameReassembler`, `"TA"` forwarded to `AudioCallback` (just copy byte to line `AudioPlayer`, without operation blocking). |
| `ControlClient` & `Protocol` | `android-app/src/main/java/com/revdesk/client/{ControlClient,Protocol}.java` | Adding `CAP_AUDIO`, `MSG_SET_AUDIO`, `MSG_TCP_AUDIO_FRAME`, `MSG_AUDIO_STATUS`, `AUDIO_*`, `sendSetAudio(boolean)`, and parsing audio headers. |
| `MainActivity`, `activity_main.xml`, `strings.xml` | `android-app/` | Checkbox **"Play the Mac audio on the tablet."** in the dial pane, button **`Audio: On` / `Audio: Off`** at HUD 3 fingers, the status is brief `audio: ...` in the HUD text, as well as the integration of lifecycle (`onPause`, `onDestroy`, disconnect, reconnect). |

---

## 3. Spesifikasi Wire Protocol (v1, Backward-Compatible)

All multi-byte integers are formatted **big-endian**, synchronous byte-for-byte between `Protocol.swift` and `Protocol.java`.

### 3.1 Capability & Negosiasi
- **`HELLO` byte 10 (`capabilities`):**
  - Bit `0` (`0x01`): `CAP_TOUCH_INPUT` (is already there).
  - Bit `1` (`0x02`): `CAP_AUDIO` (new). Old hosts ignore unknown bits.
- **`AUTH_OK` byte 15 opsional (`audioState`):**
  - `AUTH_OK` length rose from 15 to 16 bytes (`length >= 14` remained accepted).
  - The old client ignores byte 15; the old host does not send bytes 15 → read client as `AUDIO_UNAVAILABLE (0)`.
- **Value `AudioState` (`UInt8`):**
  - `0 = unavailable` — older host, mode `--test-pattern`, client does not send `CAP_AUDIO`, or audio capture failed to start.
  - `1 = off` host supports audio, currently disabled by tablet.
  - `2 = active` host is capturing and sending audio.
  - Unknown future value read as `unavailable`.

3.2 Control Messages New

| Kode | Name | Direction | Payload |
|---|---|---|---|
| `0x15` | `MSG_SET_AUDIO` | Tablet → Host | 1 byte: `0 = off`, `1 = on`Another value rejected (`invalidValue`). |
| `0x16` | `MSG_TCP_AUDIO_FRAME` | Host → Tablet | 1 `AudioFrame` (format equals UDP audio payload after 12 bytes header). |
| `0x17` | `MSG_AUDIO_STATUS` | Host → Tablet | 1 byte: `AudioState` (`0`, `1`, or `2`). |

`ControlServer.fromClient` only accept `.setAudio` from the client; `.tcpAudioFrame` and `.audioStatus` rejected when sent from client. `ControlFrameReader.java` raise the limit `type` from `MSG_SHOW_KEYBOARD (0x14)` to `MSG_AUDIO_STATUS (0x17)`- Limitation. `MAX_TCP_PAYLOAD` fixed `65_536` bytes (far above 978 bytes `AudioFrame`).

### 3.3 Datagram UDP Audio & Format `AudioFrame`

Audio UDP header (12 bytes, at the same UDP tablet port):

```text
Offset  Size  Field
0       2     magic = "TA" (0x54, 0x41)
2       1     version = 0x01
3       1     flags = 0x00 (reserved)
4       8     sessionId (u64)
12      ...   AudioFrame
```

`AudioFrame` format (identical on UDP and payload `MSG_TCP_AUDIO_FRAME` ):

```text
Offset  Size  Field
0       4     seq (u32, wrapping counter per session)
4       2     sampleRate (u16, 48000 in v1)
6 1 channels (u8, must be 2 on v1)
7       1     flags (u8, 0x00 reserved)
8 2 sampleCount (u16, number of frames per channel; 1..1024, default 960 = 20 ms @ 48 kHz )
10      4*C   per-channel initial state (C = 2 → 8 byte):
                predictor: i16 (sample PCM16 just before frame 0)
                stepIndex: u8  (0..88)
                reserved:  u8  (0x00)
18      N     data nibble: ceil(sampleCount * channels / 2) byte
```

For `channels = 2` and `sampleCount = 960` :
- Size `data nibble` = `960 * 2 / 2 = 960` byte.
- Copying: 1 byte per frame `i` (`0 ..< sampleCount`), **low nibble (`byte & 0x0F`) = left channel (L)**, **high nibble (`(byte >> 4) & 0x0F`) = right channel (R)**.
- Total `AudioFrame` = `10 + 8 + 960 = 978` byte.
- Total datagram UDP = `12 + 978 = 990` bytes (always below `maxUdpDatagram = 1_200` byte, zero IP fragmentation.
- Active (non-silent) data rate: `990 × 50 packets/s = 49.5 KB/s ≈ 396 kbps`.

### 3.4 Algoritma IMA-ADPCM (Baku & Deterministik)
- Using DVI/IMA-ADPCM standard tables `indexTable[16]` and `stepTable[89]`.
- For every channel, state `(predictor, stepIndex)` initialized at the start of the package of the sample stored in the header (or reset to `(0, 0)` at the start of the session encoding, then continued between packages so there is no wave surge at the package boundary; but **decoder** always use the state of the package header so that each package remains 100% independent when it comes to the loss packet.
- `predictor` is clamped to `[-32768, 32767]` and `stepIndex` is clamped to `[0, 88]` on every sample.
- Header `AudioFrame` valid bila: `sampleRate == 48_000` on v1 (decoder rejects rate/channel other than supported without crash), `channels == 2`, `1 <= sampleCount <= 1024`, all over `stepIndex <= 88`, and byte payload length exactly equal to `10 + 4 * channels + (sampleCount * channels + 1) / 2` (for stereo 960 frames: `978` byte).

---

## 4. Runtime Behavior, Transition State & Handling Error

1. **Connect Time:**
   - Tablet always sends `CAP_AUDIO` at `HELLO` so that the HUD toggle button can be used at any time during host support.
   - If `AUTH_OK.audioState` no. `AUDIO_UNAVAILABLE` and checkbox **"Play the Mac audio on the tablet."** on, tablet immediately send `MSG_SET_AUDIO(1)`.
   - If the tablet does **reconnect** (Wi-Fi blip), `audioRequested` host reset to `false`; tablet resends `MSG_SET_AUDIO(1)` after `AUTH_OK` if the audio toggle is still active.
2. **Toggle Audio Live (three-finger HUD):**
   - Tap the button `Audio: Off` → Save `audio_enabled = true`, send `MSG_SET_AUDIO(1)`, start `AudioPlayer` when `AUDIO_STATUS(active)` accepted (or immediately ready to receive the package).
   - Tap the `Audio: On` key → Save `audio_enabled = false`, send `MSG_SET_AUDIO(0)`, stop & off `AudioTrack` immediately on the tablet; host disable `capturesAudio` and send `AUDIO_STATUS(off)`.
3. **Live toggle in `ScreenCaptureService`:**
   - Host tries to update `SCStream` with `updateConfiguration(makeConfiguration())`.
   - If `SCStream` hasn't added the `.audio` output yet, `addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)` is called on the first time audio is enabled (or managed with `audioOutputAdded` flag to avoid duplicates).
   - If `updateConfiguration` or `addStreamOutput` throwing error on active stream, host fallback stops and restarts `SCStream` once with configuration `capturesAudio` if it still fails, the host notes warning, keeps the video running, and sends `MSG_AUDIO_STATUS(unavailable)`.
4. **Hening, Gap, & Antrean:**
   - `AudioEncoder` passing chunk 960 frames with all of his Int16 samples. `0` When the sound comes back, `audioSeq` jumping is natural; `AudioPlayer` see pause / queue empty, again fill jitter buffer 2 package (`40 ms`) then rotate without pop.
   - If the UDP package is missing or coming out of order (`seqDiff(seq, lastSeq) <= 0`), old packages removed; if `seqDiff > 1`, `AudioPlayer` keep decoding new package from header `predictor`/`stepIndex`- On its own.
   - In line. `AudioPlayer` reaches `6` packages (for example because of temporary Wi-Fi), packages are longest removed before new packages come in so that the maximum audio delay stays under control (~120 ms) and does not accumulate.
5. **Lifecycle Tablet & Host:**
   - `onPause`, `onDestroy`, keys `Putuskan`, or `ControlClient` fatal error: tablet sending `DISCONNECT`, stop `AudioPlayer`, and take off `AudioTrack`.
   - When the client session ends in the host (or `shutdown`), `capturesAudio` set to `false`, buffer `AudioEncoder` reset, and `audioSeq` is reset to `0`.
   - In fashion `--test-pattern` (no `SCStream`), hosts always answer `AUDIO_UNAVAILABLE`.
6. **Old Host/APK Compatibility:**
   - New APK + old host: `AUTH_OK` only 14/15 byte → `audioState = unavailable`, `hudAudio` key hidden, HUD text showing `audio: not supported by host` .
   - Old APK + new host: old APK does not send `CAP_AUDIO`, so hosts don't activate audio and don't send `MSG_AUDIO_STATUS` nor `MSG_TCP_AUDIO_FRAME` (and `AUTH_OK` remain safe read because old APK only reads 14/15 bytes first and ignores bytes 15).

---

## 5. UI Tablet

- **Link pane (`activity_main.xml`, `strings.xml`):**
  - New piece. **Audio** (below **Touch**): checkbox `audioCheck` labeled **"Play the Mac audio on the tablet."** (default not checked).
  - Updating `security_hint` to call `"Video, audio, touch and keyboard input are sent without encryption..."`.
  - Updating `usage_hint` to mention the audio toggle button at HUD 3 fingers.
- **three-finger HUD:**
  - Button `hudAudio` (`Audio: On` / `Audio: Off`) appear only when the host supports audio (`audioState != AUDIO_UNAVAILABLE`).
  - Text line `hudText` display `audio: on`, `audio: off`, or `audio: not supported by host`.

---

## 6. Test plan & Verification

1. **Unit test Swift (`mac-host/Tests/RevDeskCoreTests/`):**
   - `ImaAdpcmCodec`: round-trip sinus wave (SNR/sharing maximum normal for ADPCM 4-bit), extreme value `-32768` / `32767` without overflow, separate L v. R canals, total silence chunk detection.
   - UDP audio packages `"TA"` and `AudioFrame` TCP: symmetrical encode/decode, wrong magic/version rejection, `channels != 2`, `sampleCount == 0` or `> 1024`, `stepIndex > 88`, payload is truncated.
   - Golden test vector remains (array byte hexadecimal + expected PCM16 output) copied identically into Java's test to prove Swift Interoperability Java byte-for-byte.
   - Backward-compat `HelloPayload` (`CAP_AUDIO`), `AuthOkPayload` (14, 15, and 16 bytes), `SetAudioPayload`, `AudioStatusPayload`, and rejection `SET_AUDIO` with invalid byte.
2. **Unit test Java (`android-app/test.sh`):**
   - `ImaAdpcmDecoderTest` : validate gold vector identical to Swift, separation L/R, and invalid package rejection.
   - `ProtocolTest`: round-trip `CAP_AUDIO`, `MSG_SET_AUDIO`, `MSG_AUDIO_STATUS`, `MSG_TCP_AUDIO_FRAME`, `AUTH_OK` 14/15/16 bytes, and magic validation `"TA"`.
   - `ClientLoopbackTest`: handshake with `CAP_AUDIO`, delivery `MSG_SET_AUDIO(1/0)`, reception `MSG_AUDIO_STATUS`, and receipts `MSG_TCP_AUDIO_FRAME`.
3. **Build & Real Device Tests (`SM-T285`):**
   - `cd mac-host && swift test && swift build -c release --product revdesk-host && bash build-app.sh`
   - `bash android-app/test.sh && bash android-app/build.sh`
   - Install APK to SM-T285 (`adb install -r android-app/build/RevDesk-SM-T285.apk`).
   - Manual test checklist on device:
     - Initial audio defaults are off; touch & control videos remain normal.
     - Turn on the audio from the connector panel and play the video/YouTube at Mac → Voice was clearly heard on the tablet without delaying and without breaking video.
     - Turn off/enable live audio via HUD 3 fingers → audio stop/run without reconnect.
     - Test in backup TCP mode (the current CLI CLI Terminal) and in UDP mode (`RevDesk.app` if given Local Network permissions).
     - Test `onPause` (Press Home) and back on → `AudioTrack` clean release when pause and audio re-connect on return.
     - Check `adb logcat -s RevDesk` to make sure there is no spam error or memory/CP leak high.
