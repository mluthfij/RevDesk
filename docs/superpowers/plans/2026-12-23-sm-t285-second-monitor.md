# SM-T285 Wireless Second Monitor Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Membangun sistem *wireless second monitor* (Extended Display) dari MacBook Pro M1 Pro ke Samsung Galaxy Tab A 7.0 (`SM-T285`, LineageOS 14.1.1 / Android 7.1) melalui Wi-Fi 2.4 GHz dengan latensi ultra-rendah, beserta APK Android ringan hasil build lokal.

**Architecture:** Dua komponen *self-contained* tanpa dependency pihak ketiga: `mac-host/` (Swift executable memakai `CGVirtualDisplay` → `ScreenCaptureKit` NV12 `queueDepth=1` → `VideoToolbox` H.264 Baseline 0 B-frames → UDP MTU 1200 B + TCP Control) dan `android-app/` (Java murni Views API dibuild langsung via SDK CLI `aapt2`/`javac`/`d8`/`zipalign`/`apksigner`, memakai `MediaCodec` hardware langsung ke `SurfaceView` dengan `WIFI_MODE_FULL_HIGH_PERF`). Autentikasi menggunakan pairing PIN 6 digit dengan HMAC-SHA256 challenge-response dan `sessionId` 64-bit.

**Tech Stack:** Swift 6.4.4 (`arm64-apple-macosx27.2.0`), CoreGraphics, ScreenCaptureKit, VideoToolbox, CryptoKit, Network/Foundation; Android SDK `platforms/android-35`, `build-tools/34.0.0` (`aapt2`, `d8`, `zipalign`, `apksigner`), OpenJDK 25 (`Android Studio.app/Contents/jbr`), Java 8 bytecode (`--release 8`), `MediaCodec`, `NsdManager`, `WifiManager`, `SurfaceView`.

**Spec:** [2026-12-23-sm-t285-second-monitor-design.md](../specs/2026-12-23-sm-t285-second-monitor-design.md)

## Global Constraints

- **Target Mac Host:** MacBook Pro M1 Pro, `arm64`, macOS 27.2.1, Apple Swift 6.4.4.
- **Target Android Client:** SM-T285, LineageOS 14.1.1 (Android 7.1, API 25), RAM 1.5 GB, **1280×800 (16:10)**, Wi-Fi **2.4 GHz saja (`802.11 b/g/n`)**.
- **Android API level:** `minSdk = 23`, `compileSdk = 35`, `targetSdk = 35`, bytecode `--release 8`.
- **Protokol TCP Control:** `magic = 0x54 0x4D ("TM")`, `version = 0x01`, big-endian, max `length = 65536` byte, `TCP_NODELAY = true`, port default `47910`, mDNS `_revdesk._tcp.`.
- **Protokol UDP Video:** `magic = 0x54 0x56 ("TV")`, `version = 0x01`, header tetap **28 byte**, max datagram **1200 byte**, max payload chunk **1172 byte**, `IP_TOS = 0xB8` (DSCP EF).
- **Video default:** H.264 Baseline, 0 B-frames, `MaxFrameDelayCount = 0`, 1280×800, 60 fps (auto-fallback 30 fps), bitrate default `2500 kbps` (preset `1500`/`2500`/`4000`, valid range `1000..6000`).
- **Keamanan:** Pairing PIN 6 digit acak per startup (`SecRandomCopyBytes`), HMAC-SHA256 challenge-response (`nonce` 32B, pesan `nonce || "revdesk-v1"`), rate-limit 5 gagal/60s (cooldown 30s), `sessionId` 64-bit, payload UDP tanpa enkripsi (khusus Wi-Fi pribadi tepercaya), zero PII di log.
- **Git & Commit:** Remote `https://github.com/mluthfij/SecondMonitorSM-T285.git`, branch `main`, atomic & semantic commits per unit kerja (`feat(mac-host): ...`, `feat(android): ...`, `test: ...`, `docs: ...`). Push hanya saat diminta user.
- **Nol dependency pihak ketiga berat** di `mac-host` maupun `android-app`.

## Review Focus

1. **Fragment UDP datang acak (*out-of-order*) atau satu paket hilang di Wi-Fi 2.4 GHz:** `FrameReassembler` harus merakit fragment acak dengan benar, dan ketika `frameSeq` melompat saat frame sebelumnya belum lengkap, harus langsung membuang frame korup, mengaktifkan `awaitingKeyframe = true`, dan memicu `REQUEST_IDR` (di-throttle min 150 ms) tanpa menunggu timeout panjang.
2. **Header TCP/UDP korup atau `length`/`fragCount` terlalu besar (serangan/noise LAN):** Parser di Swift dan Java wajib menolak `length > 65536`, `fragCount == 0`, `fragCount > MAX_FRAGMENTS`, atau `fragIdx >= fragCount` tanpa melempar OOM/crash.
3. **Koneksi Wi-Fi terputus atau app masuk background:** `WifiLock` & `MediaCodec` dilepas bersih saat `onPause`/`onDestroy`; `mac-host` menahan `CGVirtualDisplay` selama grace period 15 detik sebelum melepasnya; Android mencoba reconnect dengan backoff `1s → 2s → 4s`.
4. **Hardware decoder LineageOS 14.1 menolak 60 fps atau memerlukan Annex-B SPS/PPS:** `H264DecoderRenderer` harus mendeteksi kegagalan konfigurasi/codec pada 60 fps lalu otomatis meminta `UPDATE_PARAMS(reqFps=30)` dan selalu menambahkan prefix `00 00 00 01` saat mengirim `csd-0`/`csd-1` maupun inline SPS/PPS di keyframe.
5. **PIN salah / *brute-force* di LAN & paket UDP dari IP/session asing:** `ControlServer` menolak PIN salah dengan perbandingan *constant-time*, mengunci IP setelah 5 kegagalan dalam 60 detik selama 30 detik, dan `UdpVideoReceiver` membuang semua datagram yang `sessionId`-nya tidak cocok.

---

### Task 1: Mac Host Scaffold, Binary Protocol & Security Primitives

**Files:**
- Create: `mac-host/Package.swift`
- Create: `mac-host/Sources/RevDeskCore/Protocol.swift`
- Create: `mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift`

**Interfaces:**
- Produces:
  - `enum ProtocolConstants` (`tcpMagic`, `udpMagic`, `version`, `maxTcpPayload`, `udpHeaderSize`, `maxUdpDatagram`, `maxUdpPayload`, `defaultPort`, `serviceType`, `minIdrIntervalNs`)
  - `enum ControlMessageType: UInt8` (`hello=0x01` .. `disconnect=0x0C`)
  - `struct ControlFrame` (`encode() -> Data`, `static decode(from: Data) throws -> (frame: ControlFrame, bytesConsumed: Int)?`)
  - `struct UdpVideoHeader` (`flags`, `sessionId`, `frameSeq`, `fragIdx`, `fragCount`, `ptsUs`, `encode(into:)`, `static decode(from:) -> UdpVideoHeader?`)
  - `enum PacketFragmenter` (`static fragment(frameData: Data, sessionId: UInt64, frameSeq: UInt32, ptsUs: UInt64, isKeyframe: Bool) -> [Data]`)
  - `enum PairingCrypto` (`static generatePin6() -> String`, `static generateNonce32() -> Data`, `static generateSessionId() -> UInt64`, `static computeProof(pin: String, nonce: Data) -> Data`, `static verifyProof(pin: String, nonce: Data, proof: Data) -> Bool`)
  - `final class AuthRateLimiter` (`func isBlocked(ip: String, now: UInt64) -> Bool`, `func recordFailure(ip: String, now: UInt64)`, `func recordSuccess(ip: String)`)
  - `final class IdrThrottle` (`func shouldAllow(nowNs: UInt64) -> Bool`)

- [ ] **Step 1: Buat `mac-host/Package.swift` (executable target + library target agar mudah diuji `swift test`)**

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RevDeskHost",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RevDeskCore", targets: ["RevDeskCore"]),
        .executable(name: "revdesk-host", targets: ["RevDeskHost"]),
    ],
    targets: [
        .target(
            name: "RevDeskCore",
            path: "Sources/RevDeskCore"
        ),
        .executableTarget(
            name: "RevDeskHost",
            dependencies: ["RevDeskCore"],
            path: "Sources/RevDeskHost"
        ),
        .testTarget(
            name: "RevDeskCoreTests",
            dependencies: ["RevDeskCore"],
            path: "Tests/RevDeskCoreTests"
        ),
    ]
)
```

- [ ] **Step 2: Tulis unit test yang gagal terlebih dahulu di `mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift`**

Tes mencakup:
- Round-trip encode/decode `ControlFrame` (endianness big-endian, partial buffer returns `nil`, invalid magic throws, `length > 65536` throws)
- `PacketFragmenter` boundary: 1 byte, tepat 1172 byte (1 datagram), 1173 byte (2 datagram), flag `END_OF_FRAME` hanya di fragment terakhir, flag `KEYFRAME` di semua fragment I-frame
- `PairingCrypto`: panjang PIN 6 digit numerik, `verifyProof` benar vs salah vs nonce beda
- `AuthRateLimiter`: 4 gagal belum terblokir, gagal ke-5 terblokir selama 30s, lewat 30s terbuka lagi, `recordSuccess` reset counter
- `IdrThrottle`: request pertama diizinkan, request kedua 50 ms kemudian ditolak, 150 ms kemudian diizinkan

- [ ] **Step 3: Jalankan test untuk memastikan gagal**

Run: `cd mac-host && swift test`
Expected: FAIL (module `RevDeskCore` belum memiliki file sumber).

- [ ] **Step 4: Implementasikan `mac-host/Sources/RevDeskCore/Protocol.swift` (minimal & idiomatic)**

Gunakan `CryptoKit.HMAC<SHA256>` untuk pairing, `SecRandomCopyBytes` untuk PIN/nonce/sessionId, dan perbandingan *constant-time* (XOR loop) untuk `verifyProof`. Pastikan `Protocol.swift` juga menyediakan helper `Data` big-endian read/write dan `HelloPayload` / `AuthOkPayload` / `VideoConfigPayload` / `UpdateParamsPayload` codec yang ketat memvalidasi panjang & batas (`fps ∈ {30, 60}`, `bitrateKbps ∈ 1000...6000`).

- [ ] **Step 5: Jalankan `swift test` dan pastikan lulus**

Run: `cd mac-host && swift test`
Expected: PASS semua test `ProtocolTests`.

- [ ] **Step 6: Commit atomik**

```bash
git add mac-host/Package.swift mac-host/Sources/RevDeskCore/Protocol.swift mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift
git commit -m "feat(mac-host): add binary protocol, fragmentation, and HMAC pairing"
```

---

### Task 2: Mac Host Virtual Display Manager (`CGVirtualDisplay`)

**Files:**
- Create: `mac-host/Sources/RevDeskHost/VirtualDisplayManager.swift`

**Interfaces:**
- Produces:
  - `enum VirtualDisplayError: Error, LocalizedError`
  - `final class VirtualDisplayManager` (`init(name: String, width: Int, height: Int, refreshRate: Double)`, `func start() throws -> CGDirectDisplayID`, `func stop()`, `var displayID: CGDirectDisplayID?`)

- [ ] **Step 1: Implementasikan `VirtualDisplayManager.swift` via Objective-C runtime dinamis**

Gunakan `NSClassFromString` untuk `CGVirtualDisplayDescriptor`, `CGVirtualDisplay`, `CGVirtualDisplayMode`, dan `CGVirtualDisplaySettings`. Verifikasi setiap class & selector sebelum memanggil dengan `@convention(c)` `method_getImplementation` / `objc_msgSend` (aman di Swift 6 tanpa crash `KVC` atau `NSSelectorFromString` tak tercek). Konfigurasi `maxPixelsWide`, `maxPixelsHigh`, `sizeInMillimeters` (rasio fisik ~7 inch diagonal ≈ `151 × 94 mm` agar scaling macOS proporsional!), `vendorID = 0x1A2B`, `productID = 0x0285`, `serialNum = 1`, `queue = DispatchQueue.main`, `hiDPI = false`, mode tunggal `(width, height, refreshRate)`. Jika salah satu class/selector tidak tersedia, lempar `VirtualDisplayError.unavailable(detail:)` dengan nama exact yang gagal.

- [ ] **Step 2: Buat stub `mac-host/Sources/RevDeskHost/main.swift` sementara hanya untuk verifikasi kompilasi**

- [ ] **Step 3: Build untuk memverifikasi kompilasi Swift 6**

Run: `cd mac-host && swift build`
Expected: PASS tanpa error.

- [ ] **Step 4: Verifikasi cepat `CGVirtualDisplay` di macOS 27.2.1**

Tambahkan flag uji sementara atau jalankan binary dengan `--probe-display` (tahan 3 detik lalu stop) dan verifikasi `displayID` valid & non-zero serta muncul di output stdout.

- [ ] **Step 5: Commit atomik**

```bash
git add mac-host/Sources/RevDeskHost/VirtualDisplayManager.swift mac-host/Sources/RevDeskHost/main.swift
git commit -m "feat(mac-host): add CGVirtualDisplay dynamic runtime manager"
```

---

### Task 3: Zero-Copy Capture & Low-Latency H.264 Encoder

**Files:**
- Create: `mac-host/Sources/RevDeskHost/ScreenCaptureService.swift`
- Create: `mac-host/Sources/RevDeskHost/VideoEncoder.swift`
- Create: `mac-host/Sources/RevDeskCore/AnnexBConverter.swift`
- Create: `mac-host/Tests/RevDeskCoreTests/AnnexBConverterTests.swift`

**Interfaces:**
- Consumes: `RevDeskCore.ProtocolConstants`
- Produces:
  - `enum AnnexBConverter` (`static let startCode: [UInt8]`, `static func extractParameterSets(sps: Data, pps: Data) -> Data`, `static func avccToAnnexB(sampleBufferData: Data, nalLengthSize: Int, prependSpsPps: (sps: Data, pps: Data)? ) -> Data`)
  - `struct EncodedFrame` (`data: Data`, `isKeyframe: Bool`, `ptsUs: UInt64`, `sps: Data?`, `pps: Data?`)
  - `final class VideoEncoder` (`init(width: Int, height: Int, fps: Int, bitrateKbps: Int, onFrame: @escaping (EncodedFrame) -> Void)`, `func start() throws`, `func encode(pixelBuffer: CVPixelBuffer, ptsUs: UInt64)`, `func forceKeyframe()`, `func update(fps: Int, bitrateKbps: Int)`, `func stop()`, `var latestSpsPps: (sps: Data, pps: Data)?`)
  - `final class ScreenCaptureService` (`init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, onFrame: @escaping (CVPixelBuffer, UInt64) -> Void)`, `func start() async throws`, `func updateFps(_ fps: Int) async throws`, `func stop() async`)

- [ ] **Step 1: Tulis failing test `AnnexBConverterTests.swift`**

Tes menguji konversi AVCC length-prefixed (4 byte) menjadi Annex-B (`00 00 00 01`), multi-NAL dalam satu sample, invalid/truncated NAL length ditolak aman (return empty, tidak crash), dan inline prepend SPS+PPS pada keyframe.

- [ ] **Step 2: Jalankan `swift test` (pastikan gagal)**

Run: `cd mac-host && swift test --filter AnnexBConverterTests`
Expected: FAIL.

- [ ] **Step 3: Implementasikan `AnnexBConverter.swift`, `VideoEncoder.swift`, dan `ScreenCaptureService.swift`**

Detail wajib di `VideoEncoder.swift`:
- `kCMVideoCodecType_H264`, `kVTCompressionPropertyKey_RealTime = kCFBooleanTrue`
- `kVTCompressionPropertyKey_AllowFrameReordering = kCFBooleanFalse`
- `kVTCompressionPropertyKey_MaxFrameDelayCount = 0`
- `kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality = kCFBooleanTrue`
- `kVTCompressionPropertyKey_ProfileLevel = kVTProfileLevel_H264_Baseline_AutoLevel`
- `kVTCompressionPropertyKey_AverageBitRate = bitrateKbps * 1000`
- `kVTCompressionPropertyKey_DataRateLimits = [bytesPerSec * 1.25, 1.0]`
- `kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration = 2.0`
- Ekstrak SPS & PPS via `CMVideoFormatDescriptionGetH264ParameterSetAtIndex`, simpan di `latestSpsPps`, prepend inline sebelum IDR setiap keyframe.
- `ScreenCaptureService.swift`: cek `CGPreflightScreenCaptureAccess()` sebelum start; jika `false`, lempar error jelas dengan instruksi membuka *System Settings → Privacy & Security → Screen Recording*. Gunakan `queueDepth = 1`, `pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`, `showsCursor = true`, `minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))`.

- [ ] **Step 4: Jalankan `swift test` dan `swift build`**

Run: `cd mac-host && swift test && swift build`
Expected: PASS semua test & build bersih.

- [ ] **Step 5: Commit atomik**

```bash
git add mac-host/Sources/RevDeskCore/AnnexBConverter.swift mac-host/Tests/RevDeskCoreTests/AnnexBConverterTests.swift mac-host/Sources/RevDeskHost/VideoEncoder.swift mac-host/Sources/RevDeskHost/ScreenCaptureService.swift
git commit -m "feat(mac-host): add NV12 ScreenCaptureKit and low-latency VideoToolbox H264 encoder"
```

---

### Task 4: Mac Host Network Server, Bonjour, Grace Period & CLI

**Files:**
- Create: `mac-host/Sources/RevDeskHost/UdpVideoSender.swift`
- Create: `mac-host/Sources/RevDeskHost/ControlServer.swift`
- Create: `mac-host/Sources/RevDeskHost/HostSession.swift`
- Modify: `mac-host/Sources/RevDeskHost/main.swift`

**Interfaces:**
- Consumes: `RevDeskCore.*`, `VirtualDisplayManager`, `ScreenCaptureService`, `VideoEncoder`
- Produces: Executable CLI `mac-host/.build/debug/revdesk-host` (dan `release`) dengan opsi `--port`, `--fps`, `--bitrate`, `--width`, `--height`, `--grace-seconds`, `--pin` (opsional khusus test lokal; default acak CSPRNG), `--probe-display`.

- [ ] **Step 1: Implementasikan `UdpVideoSender.swift`**

Gunakan BSD socket UDP (`socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)`) agar kita punya kontrol langsung atas `setsockopt`:
- `IP_TOS = 0xB8` (DSCP EF — Express Forwarding)
- `SO_SNDBUF = 131072` (128 KB)
Panggil `PacketFragmenter.fragment(...)` dan kirim tiap datagram ke `(clientIP, clientUdpPort)` tanpa blocking panjang; log metrik periodik (FPS, kbps, dropped send count) tiap 5 detik tanpa membanjiri stdout.

- [ ] **Step 2: Implementasikan `ControlServer.swift`**

Gunakan `Network.framework` (`NWListener` TCP dengan `parameters.tcp.noDelay = true` dan `listener.service = NWListener.Service(type: "_revdesk._tcp.", txtRecord: ...)`).
Alur koneksi:
1. Terima `HELLO` → jika sudah ada client aktif, kirim `AUTH_FAIL(BUSY)` dan tutup.
2. Cek `AuthRateLimiter.isBlocked(ip:)` → jika terblokir, tutup.
3. Kirim `CHALLENGE(nonce32)`.
4. Terima `AUTH_PROOF` → `PairingCrypto.verifyProof`; jika salah, `recordFailure` + `AUTH_FAIL(BAD_PIN)`.
5. Jika benar → `recordSuccess`, terbitkan `sessionId`, kirim `AUTH_OK`, simpan alamat client (IP + `udpPort` + `transportMode`), panggil callback `onClientAuthenticated`.
6. Tangani `REQUEST_IDR` (lewat `IdrThrottle`), `UPDATE_PARAMS` (validasi rentang & teruskan ke encoder/capture), `PING` → balas `PONG`, `DISCONNECT` → tutup bersih.
7. Sediakan `sendVideoConfig(sps:pps:)` dan `sendTcpVideoFrame(frameSeq:flags:ptsUs:data:)` (dengan drop frame jika send sebelumnya masih tertahan supaya TCP fallback tidak menumpuk lag!).

- [ ] **Step 3: Implementasikan `HostSession.swift` & `main.swift`**

- `HostSession` menahan `CGVirtualDisplay` selama `graceSeconds` (default 15s) ketika client putus; jika client reconnect dalam periode itu, langsung kirim `VIDEO_CONFIG` + `forceKeyframe()` tanpa menghancurkan display!
- Cetak informasi startup ke terminal: alamat IP LAN Mac, port, PIN 6 digit acak, dan peringatan keamanan bahwa payload UDP hanya untuk Wi-Fi pribadi tepercaya.
- Tangani `SIGINT`/`SIGTERM` (stop capture → stop encoder → close server → stop virtual display) dengan bersih.

- [ ] **Step 4: Build release & uji loopback CLI**

Run: `cd mac-host && swift build -c release && ./.build/release/revdesk-host --probe-display`
Expected: PASS build release, dan `--probe-display` melaporkan `displayID` valid lalu keluar bersih.

- [ ] **Step 5: Commit atomik**

```bash
git add mac-host/Sources/RevDeskHost/UdpVideoSender.swift mac-host/Sources/RevDeskHost/ControlServer.swift mac-host/Sources/RevDeskHost/HostSession.swift mac-host/Sources/RevDeskHost/main.swift
git commit -m "feat(mac-host): add Bonjour TCP control server, UDP DSCP sender, and CLI session"
```

---

### Task 5: Android Build Pipeline, Protocol Parity & `FrameReassembler`

**Files:**
- Create: `android-app/test.sh`
- Create: `android-app/src/main/java/com/revdesk/client/Protocol.java`
- Create: `android-app/src/main/java/com/revdesk/client/FrameReassembler.java`
- Create: `android-app/src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java`

**Interfaces:**
- Produces:
  - `Protocol` (konstanta identik dengan `Protocol.swift`, `encodeControlFrame`, `readControlFrame`, `decodeUdpHeader`, `computeAuthProof`, `toAnnexB`, codec `HelloPayload`/`AuthOkPayload`/`VideoConfigPayload`/`UpdateParamsPayload`)
  - `FrameReassembler` (`init(int maxFrameBytes, int maxFragments)`, `Result feed(byte[] datagram, int length, long expectedSessionId)`, mengembalikan `NONE`, `FRAME_READY` dengan array buffer internal & panjang, atau `GAP_DETECTED` dengan `awaitingKeyframe = true` & `needsIdr = true`)
  - `android-app/test.sh` (compile + jalankan test JVM tanpa download dependency)

- [ ] **Step 1: Tulis `ProtocolAndReassemblerTest.java` (zero-dep runner `main`)**

Tes mencakup:
- Vektor uji byte-per-byte identik dengan `Protocol.swift` (TCP frame encode/decode, UDP header 28 byte, HMAC-SHA256 `computeAuthProof`)
- Fragment masuk acak (idx 2, 0, 1) → menghasilkan `FRAME_READY` tepat saat idx 1 masuk
- `frameSeq` melompat saat frame sebelumnya belum lengkap → `GAP_DETECTED` + `needsIdr = true`, menolak P-frame sampai menerima `KEYFRAME` utuh
- Frame usang (`frameSeq < lastCompletedSeq`) diabaikan
- `sessionId` salah diabaikan
- `fragCount == 0`, `fragCount > maxFragments`, `fragIdx >= fragCount`, dan `length > maxFrameBytes` ditolak aman tanpa exception

- [ ] **Step 2: Buat `android-app/test.sh` & jalankan untuk memastikan gagal**

Run: `bash android-app/test.sh`
Expected: FAIL (kelas `Protocol` dan `FrameReassembler` belum ada).

- [ ] **Step 3: Implementasikan `Protocol.java` dan `FrameReassembler.java`**

Gunakan *pre-allocated* `byte[]` buffer (mis. 512 KB max frame buffer) dan `boolean[] receivedFlags` di `FrameReassembler` sehingga **nol alokasi heap per paket UDP** (mencegah GC pause di SM-T285 RAM 1.5 GB!).

- [ ] **Step 4: Jalankan `android-app/test.sh` dan pastikan semua lulus**

Run: `bash android-app/test.sh`
Expected: PASS semua assertion.

- [ ] **Step 5: Commit atomik**

```bash
git add android-app/test.sh android-app/src/main/java/com/revdesk/client/Protocol.java android-app/src/main/java/com/revdesk/client/FrameReassembler.java android-app/src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java
git commit -m "feat(android): add binary protocol parity and zero-alloc FrameReassembler"
```

---

### Task 6: Android Discovery, Control Client & UDP Video Receiver

**Files:**
- Create: `android-app/src/main/java/com/revdesk/client/DiscoveryClient.java`
- Create: `android-app/src/main/java/com/revdesk/client/ControlClient.java`
- Create: `android-app/src/main/java/com/revdesk/client/UdpVideoReceiver.java`

**Interfaces:**
- Consumes: `Protocol`, `FrameReassembler`
- Produces:
  - `DiscoveryClient` (`start(Listener)`, `stop()`, callback `onServiceFound(DiscoveredHost)` & `onServiceLost(String name)`)
  - `ControlClient` (`connect(host, port, pin, udpPort, reqW, reqH, reqFps, reqBitrateKbps, preferTcp, Listener)`, `requestIdr(long lastGoodSeq)`, `updateParams(int fps, int bitrateKbps)`, `disconnect()`, auto-reconnect backoff `1s → 2s → 4s`)
  - `UdpVideoReceiver` (`bind()`, `getLocalPort()`, `start(long sessionId, FrameCallback)`, `stop()`, `setSessionId(long)`, stats: `receivedFrames`, `droppedFrames`, `gapCount`)

- [ ] **Step 1: Implementasikan `DiscoveryClient.java`**

Gunakan `NsdManager.discoverServices("_revdesk._tcp.", PROTOCOL_DNS_SD, ...)`, resolve satu-per-satu dengan antrean sederhana (karena `NsdManager` Android 7.1 mengembalikan `FAILURE_ALREADY_ACTIVE` jika memanggil `resolveService` paralel!), ekstrak host IPv4 & port, bersihkan listener di `stop()`.

- [ ] **Step 2: Implementasikan `ControlClient.java`**

- `Socket` dengan `setTcpNoDelay(true)`, connect timeout 5 detik, `setSoTimeout(10000)`.
- Lakukan alur `HELLO` → `CHALLENGE` → `AUTH_PROOF` → `AUTH_OK` / `AUTH_FAIL`.
- Kirim `PING` tiap 2 detik, hitung RTT dari `PONG`.
- Throttle `requestIdr` minimal 150 ms di sisi client (selaras dengan server).
- Jika mode `TCP Fallback`, teruskan `TCP_VIDEO_FRAME` ke `FrameCallback`.
- Reconnect otomatis saat socket putus tak disengaja (`1000ms → 2000ms → 4000ms`), kecuali user menekan Disconnect atau `AUTH_FAIL(BAD_PIN)`.

- [ ] **Step 3: Implementasikan `UdpVideoReceiver.java`**

- `DatagramSocket(0)` dengan `setReceiveBufferSize(262144)` dan `setTrafficClass(0xB8)`.
- Thread penerima berprioritas `Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)`.
- Buffer `DatagramPacket` tunggal pre-allocated (1500 byte), tidak ada `new byte[]` di dalam loop `receive`.
- Panggil `FrameReassembler.feed(...)`; bila `FRAME_READY` panggil `FrameCallback.onFrame(...)`; bila `GAP_DETECTED` panggil `FrameCallback.onGapDetected()`.

- [ ] **Step 4: Commit atomik**

```bash
git add android-app/src/main/java/com/revdesk/client/DiscoveryClient.java android-app/src/main/java/com/revdesk/client/ControlClient.java android-app/src/main/java/com/revdesk/client/UdpVideoReceiver.java
git commit -m "feat(android): add Bonjour discovery, TCP control client, and UDP receiver"
```

---

### Task 7: Android Hardware Decoder, Fullscreen UI & APK Build

**Files:**
- Create: `android-app/src/main/java/com/revdesk/client/H264DecoderRenderer.java`
- Create: `android-app/src/main/java/com/revdesk/client/MainActivity.java`
- Create: `android-app/AndroidManifest.xml`
- Create: `android-app/res/layout/activity_main.xml`
- Create: `android-app/res/values/strings.xml`
- Create: `android-app/res/values/styles.xml`
- Create: `android-app/build.sh`

**Interfaces:**
- Consumes: `DiscoveryClient`, `ControlClient`, `UdpVideoReceiver`, `Protocol`
- Produces: APK ter-sign siap pasang di `android-app/build/RevDesk-SM-T285.apk` (`minSdk 23`, `targetSdk 35`, package `com.revdesk.client`).

- [ ] **Step 1: Implementasikan `H264DecoderRenderer.java`**

- Pilih codec hardware `video/avc` terlebih dahulu lewat `MediaCodecList(REGULAR_CODECS)` (skip `OMX.google.*` dan `c2.android.*` jika ada decoder hardware); fallback ke software hanya jika tidak tersedia sambil melaporkan `isHardwareDecoder = false`.
- `MediaFormat`: `video/avc`, width/height sesuai `AUTH_OK`, `KEY_PRIORITY = 0`, `KEY_OPERATING_RATE = Short.MAX_VALUE` (dibungkus `try/catch` bila codec ROM lawas menolak key tersebut), `csd-0` = Annex-B SPS, `csd-1` = Annex-B PPS.
- Jika konfigurasi/decode di 60 fps gagal (`IllegalArgumentException` / `CodecException`), panggil `onRequireFpsFallback(30)`.
- `submitFrame(byte[] data, int length, long ptsUs)`: enqueue segera ke input buffer (`dequeueInputBuffer(10_000)` → drop jika penuh supaya tidak menahan receiver) dan panggil `drainOutput()` yang langsung me-render **hanya frame terbaru** (`releaseOutputBuffer(outIdx, true)` untuk yang terakhir, `false` untuk frame yang menumpuk).

- [ ] **Step 2: Buat `AndroidManifest.xml`, resources minimal (`res/layout/activity_main.xml`, `strings.xml`, `styles.xml`) & `MainActivity.java`**

- Izin manifest minimal: `INTERNET`, `ACCESS_NETWORK_STATE`, `ACCESS_WIFI_STATE`, `CHANGE_WIFI_MULTICAST_STATE`, `WAKE_LOCK`.
- Orientasi default `sensorLandscape` (ideal untuk 1280×800 SM-T285).
- `WifiManager.WifiLock(WIFI_MODE_FULL_HIGH_PERF, "RevDesk:StreamLock")` aktif selama streaming, dilepas di `onPause`/`onDestroy`.
- `FLAG_KEEP_SCREEN_ON` & *immersive sticky fullscreen*.
- Panel connect ringkas (tema gelap kontras tinggi, nyaman dibaca di layar TFT 7"): daftar Mac auto-discover, form manual `IP:Port`, input PIN 6 digit, switch `UDP (Low Latency)` / `TCP Fallback`, tombol `Connect`.
- Panel HUD tersembunyi default (muncul lewat double-tap atau tombol sudut kecil): status, mode, codec HW/SW, FPS aktual, RTT ms, drop/gap count, preset bitrate (`1.5`/`2.5`/`4.0` Mbps), FPS (`30`/`60`), dan `Disconnect`.
- Tidak menyimpan PIN ke disk/SharedPreferences.

- [ ] **Step 3: Buat `android-app/build.sh` dan build APK signed**

Pipeline menggunakan toolchain terverifikasi di Mac ini:
1. `JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"`
2. `aapt2 compile` + `aapt2 link` (`platforms/android-35/android.jar`, `--min-sdk-version 23`, `--target-sdk-version 35`, generate `R.java`)
3. `javac --release 8` semua Java + `R.java`
4. `d8 --min-api 23` → `classes.dex`
5. Masukkan `classes.dex` ke APK via `zip`
6. `zipalign -f -p 4`
7. `apksigner sign --ks ~/.android/debug.keystore --ks-pass pass:android --key-pass pass:android`
8. Verifikasi tanda tangan dengan `apksigner verify --verbose`.

- [ ] **Step 4: Jalankan `bash android-app/build.sh` dan cek ukuran serta verifikasi APK**

Run: `bash android-app/build.sh && ls -lh android-app/build/RevDesk-SM-T285.apk`
Expected: PASS `apksigner verify` dan file APK terbentuk (target ringan < 200 KB).

- [ ] **Step 5: Commit atomik**

```bash
git add android-app/AndroidManifest.xml android-app/build.sh android-app/res/ android-app/src/main/java/com/revdesk/client/H264DecoderRenderer.java android-app/src/main/java/com/revdesk/client/MainActivity.java
git commit -m "feat(android): add MediaCodec SurfaceView decoder, fullscreen HUD, and APK build script"
```

---

### Task 8: Verifikasi End-to-End, Dokumentasi & Panduan Uji SM-T285

**Files:**
- Create: `README.md`

**Interfaces:**
- Produces: Dokumentasi pemakaian lengkap dalam Bahasa Indonesia (build `mac-host` & APK, izin *Screen Recording* macOS, instalasi APK ke SM-T285 via `adb`, tips Wi-Fi 2.4 GHz agar latensi minimal, dan panduan *stopwatch glass-to-glass latency test*).

- [ ] **Step 1: Jalankan seluruh suite test dan build kedua komponen**

Run: `cd mac-host && swift test && swift build -c release && cd .. && bash android-app/test.sh && bash android-app/build.sh`
Expected: semua test PASS dan kedua artefak (`revdesk-host` & `RevDesk-SM-T285.apk`) siap dipakai.

- [ ] **Step 2: Smoke test loopback `mac-host` dengan Python/Swift client kecil (verifikasi handshake HMAC, `VIDEO_CONFIG`, dan clean shutdown)**

Jalankan `revdesk-host --pin 123456 --port 47999` (bila izin *Screen Recording* sudah aktif, verifikasi SPS/PPS dan stream frame H.264 diterima; bila izin belum aktif, pastikan pesan instruksi muncul jelas tanpa crash). Pastikan tidak ada proses yatim tersisa dan virtual display hilang bersih saat `SIGTERM`.

- [ ] **Step 3: Tulis `README.md` Bahasa Indonesia yang ringkas & scannable**

Sertakan:
- Arsitektur ringkas & ekspektasi latensi realistis Wi-Fi 2.4 GHz (~25–60 ms).
- Cara menjalankan `mac-host` + mengaktifkan izin *Screen Recording*.
- Cara install APK ke SM-T285 (`~/Library/Android/sdk/platform-tools/adb install -r android-app/build/RevDesk-SM-T285.apk`).
- Cara konek tanpa kabel (auto-discovery atau manual IP + PIN 6 digit).
- Checklist uji nyata di SM-T285 (stopwatch kamera *glass-to-glass*, uji 30 menit, *fallback* TCP/30 fps, reconnect Wi-Fi).
- Catatan keamanan: khusus Wi-Fi LAN pribadi tepercaya.

- [ ] **Step 4: Commit atomik**

```bash
git add README.md
git commit -m "docs: add setup, Wi-Fi tuning, and SM-T285 verification guide"
```

- [ ] **Step 5: Cek `git status` & `git log --oneline` dan serahkan hasil ke user untuk verifikasi nyata di SM-T285**

Jangan melakukan `git push` otomatis kecuali diminta user.
