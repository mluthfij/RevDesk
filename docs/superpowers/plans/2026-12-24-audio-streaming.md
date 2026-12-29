# Streaming Audio Nirkabel RevDesk Implementation Plan

> **For agentic workers:** Executing inline in this session (Native) per user instruction ("execute"). Steps follow strict TDD (failing test → minimal code → green test → atomic commit).

**Goal:** Adding audio streaming mode MacBook system → SM-T285 (IMA-ADPM 48 kHz stereo, default off, control of tablet only) via UDP `"TA"` or a backup TCP.

**Architecture:** `ScreenCaptureService` sending sample buffer `.audio` to `audioQueue` separated; `AudioEncoder` packing 960 frames (20 ms), passing total silence chunks, and compressing through `ImaAdpcmCodec` (pure Swift in `RevDeskCore`). Package sent through `UdpVideoSender` (1× non-blocking `sendto`) or `ControlServer` (`MSG_TCP_AUDIO_FRAME`). On the SM-T285, `UdpVideoReceiver` decline `"TV"` vs `"TA"`, `ImaAdpcmDecoder` ( Javapure) decode to 16-bit PCM, and `AudioPlayer` play via `AudioTrack` with a maximum line. 6 packets and jitter buffer start 2 packages.

**Tech Stack:** Swift 6.4.4 (Swift 5 language mode, `ScreenCaptureKit`, `CoreMedia`, `Network`, BSD UDP), Java 8 (`android-app`, SDK CLI `aapt2`/`javac`/`d8`/`zipalign`/`apksigner`, `minSdk 23`, `targetSdk 35`, `AudioTrack`).

**Spec:** [docs/superpowers/specs/2026-12-24-audio-streaming-design.md](../specs/2026-12-24-audio-streaming-design.md)

## Global Constraints
- Zero third-party dependencies on either Mac or Android.
- Don't need permission. `RECORD_AUDIO` in Android; Mac speakers remain on (`ScreenCaptureKit`, `excludesCurrentProcessAudio = true`).
- Control on/off audio from tablet only (checkbox panel connects + HUD 3 fingers); default **off**.
- The wireless v1 mandatory byte-for-byte identical format between `Protocol.swift`/`ImaAdpcmCodec.swift` and `Protocol.java`/`ImaAdpcmDecoder.java` (including the golden test vector).
- Backward-compatible: `HELLO` byte 10 (`CAP_AUDIO = 0x02`), `AUTH_OK` byte 15 opsional (`AudioState`).
- Do not log audio or PIN samples; do not save PINs to disks.
- Datagram UDP audio maks. 990 byte (< `1200` byte MTU).

## Review Focus
1. `CMSampleBuffer` of `ScreenCaptureKit` can come in any sample size (e.g. 512, 960, 1024) as well as non-interleaved Float32 Planar or interleaved Float32/Int16 format `AudioEncoder` have to handle everything without drop/rash or noise.
2. Handle `audioSeq` (`UInt32`) wraparound and late, duplicate or missing UDP packets. `AudioPlayer` drops late and duplicate packets and decodes the next packet using its header’s `predictor` and `stepIndex`, without an audible pop.
3. Total silence pause → chunk passed; when the sound resurfaced, `AudioPlayer` returned pre-buffer 2 packages without lag stacking up.
4. `SCStream.updateConfiguration` or `addStreamOutput(.audio)` failed toggle live → fallback restart `SCStream` once; if failed, videos keep running and hosts send `AUDIO_STATUS(unavailable)`.
5. `AudioTrack` / `audioQueue` - Lifecycle socket moment. `onPause`, toggle off, connect, disconnect, or old host without `CAP_AUDIO`/`AUTH_OK` byte 15.

---

### Task 1: Swift Core Protocol & `ImaAdpcmCodec` (TDD)
- Create: `mac-host/Sources/RevDeskCore/ImaAdpcmCodec.swift`
- Modify: `mac-host/Sources/RevDeskCore/Protocol.swift`
- Create: `mac-host/Tests/RevDeskCoreTests/ImaAdpcmCodecTests.swift`
- Modify: `mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift`
- Steps: write failed tests for `ImaAdpcmCodec` (round-trip sinus, extreme clipping, L/R separation, silence check, golden vector) and protocol (`CAP_AUDIO`, `AudioState`, `AUTH_OK` 14/15/16B, `MSG_SET_AUDIO`, `MSG_TCP_AUDIO_FRAME`, `MSG_AUDIO_STATUS`, UDP `"TA"` header & rejection). Run `swift test` (RED), minimal implementation, run `swift test` (GREEN), commit.

### Task 2: Mac Host Audio Capture, Encoder & Routing
- Create: `mac-host/Sources/RevDeskHostLib/AudioEncoder.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/ScreenCaptureService.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/UdpVideoSender.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/ControlServer.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/HostSession.swift`
- Steps: add `AudioEncoder` (buffer akumulasi 960 frame, Float32 planar/interleaved & Int16 interleaved, silence skip), `ScreenCaptureService` (`audioQueue`, `setAudioEnabled` + fallback restart `SCStream`), `UdpVideoSender.sendAudio` (1× non-blocking `sendto`), `ControlServer` (`setAudio`, `sendAudioStatus`, `sendTcpAudioFrame` cap `112 KB`), and `HostSession` routing. `swift test` + `swift build -c release --product revdesk-host`. Commit.

### Task 3: Android Protocol, `ImaAdpcmDecoder`, `AudioPlayer`, `UdpVideoReceiver` & `ControlClient` (TDD)
- Create: `android-app/src/main/java/com/revdesk/client/ImaAdpcmDecoder.java`
- Create: `android-app/src/main/java/com/revdesk/client/AudioPlayer.java`
- Modify: `android-app/src/main/java/com/revdesk/client/Protocol.java`
- Modify: `android-app/src/main/java/com/revdesk/client/UdpVideoReceiver.java`
- Modify: `android-app/src/main/java/com/revdesk/client/ControlClient.java`
- Create: `android-app/src/test/java/com/revdesk/client/ImaAdpcmDecoderTest.java`
- Modify: `android-app/src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java`
- Modify: `android-app/src/test/java/com/revdesk/client/ClientLoopbackTest.java`
- Modify: `android-app/test.sh`
- Steps: write failed tests (gold vector identical to Swift, broken package rejection, demux `"TV"`/`"TA"`, loopback `CAP_AUDIO` + `SET_AUDIO` + `AUDIO_STATUS` + `TCP_AUDIO_FRAME`). Run `bash android-app/test.sh` (RED), minimal implementation, run `bash android-app/test.sh` (GREEN), commit.

### Task 4: Android UI, Lifecycle & Build
- Modify: `android-app/res/layout/activity_main.xml`
- Modify: `android-app/res/values/strings.xml`
- Modify: `android-app/src/main/java/com/revdesk/client/MainActivity.java`
- Steps: add `audioCheck` (default false), `hudAudio` toggle button, an audio status line in `hudText`, persistence in `SharedPreferences("audio_enabled")`, integration `onPause`/`onDestroy`/disconnect/reconnect/`onAuthenticated`/`onAudioStatus`/`onAudioPacket`Update. `security_hint` and `usage_hint`Run. `bash android-app/build.sh`. Commit.

### Task 5: Full Verification, Install APK & Docs
- Modify: `README.md`, `docs/superpowers/specs/2026-12-24-audio-streaming-design.md` (status)
- Steps: execute `cd mac-host && swift test && swift build -c release --product revdesk-host && bash build-app.sh` and `bash android-app/test.sh && bash android-app/build.sh`, install APK on the SM-T285 (`adb install -r android-app/build/RevDesk-SM-T285.apk`), commit docs, and report results + checklist manual test to user.
