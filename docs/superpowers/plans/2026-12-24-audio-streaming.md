# Streaming Audio Nirkabel RevDesk Implementation Plan

> **For agentic workers:** Executing inline in this session (Native) per user instruction ("eksekusi"). Steps follow strict TDD (failing test → minimal code → green test → atomic commit).

**Goal:** Menambahkan mode streaming audio sistem MacBook → SM-T285 (IMA-ADPCM 48 kHz stereo, default mati, kontrol dari tablet saja) lewat UDP `"TA"` atau TCP cadangan.

**Architecture:** `ScreenCaptureService` mengirim sample buffer `.audio` ke `audioQueue` terpisah; `AudioEncoder` mengemas chunk 960 frame (20 ms), melewati chunk hening total, dan mengkompresi lewat `ImaAdpcmCodec` (pure Swift di `RevDeskCore`). Paket dikirim lewat `UdpVideoSender` (1× non-blocking `sendto`) atau `ControlServer` (`MSG_TCP_AUDIO_FRAME`). Di SM-T285, `UdpVideoReceiver` memisah `"TV"` vs `"TA"`, `ImaAdpcmDecoder` (pure Java) mendecode ke PCM 16-bit, dan `AudioPlayer` memutar via `AudioTrack` dengan antrean maks. 6 paket (drop-oldest) dan jitter buffer awal 2 paket.

**Tech Stack:** Swift 6.4.4 (Swift 5 language mode, `ScreenCaptureKit`, `CoreMedia`, `Network`, BSD UDP), Java 8 (`android-app`, SDK CLI `aapt2`/`javac`/`d8`/`zipalign`/`apksigner`, `minSdk 23`, `targetSdk 35`, `AudioTrack`).

**Spec:** [docs/superpowers/specs/2026-12-24-audio-streaming-design.md](../specs/2026-12-24-audio-streaming-design.md)

## Global Constraints
- Zero third-party dependencies di Mac maupun Android.
- Tidak memerlukan izin `RECORD_AUDIO` di Android; speaker Mac tetap bisa menyala (`ScreenCaptureKit`, `excludesCurrentProcessAudio = true`).
- Kontrol on/off audio dari tablet saja (checkbox panel sambung + tombol HUD 3 jari); default **mati**.
- Format wire v1 wajib byte-for-byte identik antara `Protocol.swift`/`ImaAdpcmCodec.swift` dan `Protocol.java`/`ImaAdpcmDecoder.java` (termasuk golden test vector).
- Backward-compatible: `HELLO` byte 10 (`CAP_AUDIO = 0x02`), `AUTH_OK` byte 15 opsional (`AudioState`).
- Jangan log sampel audio atau PIN; jangan simpan PIN ke disk.
- Datagram UDP audio maks. 990 byte (< `1200` byte MTU).

## Review Focus
1. `CMSampleBuffer` dari `ScreenCaptureKit` bisa datang dalam ukuran sampel sembarang (mis. 512, 960, 1024) serta format non-interleaved Float32 planar atau interleaved Float32/Int16 — `AudioEncoder` harus menangani semuanya tanpa drop/crash atau noise.
2. Wrap-around `audioSeq` (`UInt32`) dan paket UDP datang terlambat/ganda/hilang — `AudioPlayer` membuang duplikat/terlambat dan mendecode paket baru dari header `predictor`/`stepIndex` sendiri tanpa pop.
3. Jeda hening total → chunk dilewati; saat suara muncul kembali, `AudioPlayer` kembali pre-buffer 2 paket tanpa lag menumpuk.
4. `SCStream.updateConfiguration` atau `addStreamOutput(.audio)` gagal saat toggle live → fallback restart `SCStream` sekali; bila tetap gagal, video tetap jalan dan host mengirim `AUDIO_STATUS(unavailable)`.
5. `AudioTrack` / `audioQueue` / socket lifecycle saat `onPause`, toggle off, reconnect, disconnect, atau host lama tanpa `CAP_AUDIO`/`AUTH_OK` byte 15.

---

### Task 1: Swift Core Protocol & `ImaAdpcmCodec` (TDD)
- Create: `mac-host/Sources/RevDeskCore/ImaAdpcmCodec.swift`
- Modify: `mac-host/Sources/RevDeskCore/Protocol.swift`
- Create: `mac-host/Tests/RevDeskCoreTests/ImaAdpcmCodecTests.swift`
- Modify: `mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift`
- Steps: tulis failing tests untuk `ImaAdpcmCodec` (round-trip sinus, clipping ekstrem, separasi L/R, silence check, golden vector) + protokol (`CAP_AUDIO`, `AudioState`, `AUTH_OK` 14/15/16B, `MSG_SET_AUDIO`, `MSG_TCP_AUDIO_FRAME`, `MSG_AUDIO_STATUS`, UDP `"TA"` header & rejection). Jalankan `swift test` (RED), implementasi minimal, jalankan `swift test` (GREEN), commit.

### Task 2: Mac Host Audio Capture, Encoder & Routing
- Create: `mac-host/Sources/RevDeskHostLib/AudioEncoder.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/ScreenCaptureService.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/UdpVideoSender.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/ControlServer.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/HostSession.swift`
- Steps: tambah `AudioEncoder` (buffer akumulasi 960 frame, Float32 planar/interleaved & Int16 interleaved, silence skip), `ScreenCaptureService` (`audioQueue`, `setAudioEnabled` + fallback restart `SCStream`), `UdpVideoSender.sendAudio` (1× non-blocking `sendto`), `ControlServer` (`setAudio`, `sendAudioStatus`, `sendTcpAudioFrame` cap `112 KB`), dan `HostSession` routing. Jalankan `swift test` + `swift build -c release --product revdesk-host`. Commit.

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
- Steps: tulis failing tests (golden vector identik dengan Swift, penolakan paket rusak, demux `"TV"`/`"TA"`, loopback `CAP_AUDIO` + `SET_AUDIO` + `AUDIO_STATUS` + `TCP_AUDIO_FRAME`). Jalankan `bash android-app/test.sh` (RED), implementasi minimal, jalankan `bash android-app/test.sh` (GREEN), commit.

### Task 4: Android UI, Lifecycle & Build
- Modify: `android-app/res/layout/activity_main.xml`
- Modify: `android-app/res/values/strings.xml`
- Modify: `android-app/src/main/java/com/revdesk/client/MainActivity.java`
- Steps: tambah `audioCheck` (default false), `hudAudio` toggle button, baris status audio di `hudText`, persistensi `SharedPreferences("audio_enabled")`, integrasi `onPause`/`onDestroy`/disconnect/reconnect/`onAuthenticated`/`onAudioStatus`/`onAudioPacket`. Perbarui `security_hint` dan `usage_hint`. Jalankan `bash android-app/build.sh`. Commit.

### Task 5: Full Verification, Install APK & Docs
- Modify: `README.md`, `docs/superpowers/specs/2026-12-24-audio-streaming-design.md` (status)
- Steps: jalankan `cd mac-host && swift test && swift build -c release --product revdesk-host && bash build-app.sh` dan `bash android-app/test.sh && bash android-app/build.sh`, install APK ke SM-T285 (`adb install -r android-app/build/RevDesk-SM-T285.apk`), commit docs, dan laporkan hasil + checklist uji manual ke user.
