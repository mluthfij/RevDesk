# SM-T285 Wireless Second Monitor Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Building the *wireless second monitor* (Extended Display) system from MacBook Pro M1 Pro to Samsung Galaxy Tab A 7.0 (`SM-T285`, LineageOS 14.1.1/Android 7.1) via Wi-Fi 2.4 GHz with ultra-low latency, along with a low-level APK Android low build.

**Architecture:** Two components *self-contained* without third party dependency: `mac-host/` (Swift executable using `CGVirtualDisplay` → `ScreenCaptureKit` NV12 `queueDepth=1` → `VideoToolbox` H.264 Baseline 0 B-frames → UDP MTU 1200 B + TCP Control) and `android-app/` (A pure java Views API built live via SDK CLI `aapt2`/`javac`/`d8`/`zipalign`/`apksigner`, wear `MediaCodec` hardware directly to `SurfaceView` with `WIFI_MODE_FULL_HIGH_PERF`). Authentication uses 6-digit PIN piering with HMAC-SHA256 challenge-response and `sessionId` 64-bit.

**Tech Stack:** Swift 6.4.4 (`arm64-apple-macosx27.2.0`), CoreGraphics, ScreenCaptureKit, VideoToolbox, CryptoKit, Network/Foundation; Android SDK `platforms/android-35`, `build-tools/34.0.0` (`aapt2`, `d8`, `zipalign`, `apksigner`), OpenJDK 25 (`Android Studio.app/Contents/jbr`), Java 8 bytecode (`--release 8`), `MediaCodec`, `NsdManager`, `WifiManager`, `SurfaceView`.

**Spec:** [2026-12-23-sm-t285-second-monitor-design.md](../specs/2026-12-23-sm-t285-second-monitor-design.md)

## Global Constraints

- **Target Mac Host:** MacBook Pro M1 Pro, `arm64`, macOS 27.2.1, Apple Swift 6.4.4.
- **Target Android Client:** SM-T285, LineageOS 14.1.1 (Android 7.1, API 25), RAM 1.5 GB, **1280×800 (16:10)**, Wi-Fi **2.4 GHz only (`802.11 b/g/n`)**.
- **Android API level:** `minSdk = 23`, `compileSdk = 35`, `targetSdk = 35`, bytecode `--release 8`.
- **TCP control protocol:** `magic = 0x54 0x4D ("TM")`, `version = 0x01`, big-endian, max `length = 65536` byte, `TCP_NODELAY = true`, port default `47910`, mDNS `_revdesk._tcp.`.
- **Video UDP Protocol:** `magic = 0x54 0x56 ("TV")`, `version = 0x01`, fixed header **28 byte**, max datagram **1200 byte**, max payload chunk **1172 byte**, `IP_TOS = 0xB8` (DSCP EF).
- **Video default:** H.264 Baseline, 0 B-frames, `MaxFrameDelayCount = 0`, 1280×800, 60 fps (auto-fallback 30 fps), bitrate default `2500 kbps` (preset `1500`/`2500`/`4000`, valid range `1000..6000`).
- **Security:** Generate a random 6-digit pairing PIN at startup (`SecRandomCopyBytes`). Use HMAC-SHA256 challenge-response (32-byte `nonce`, message `nonce || "revdesk-v1"`), rate limit to 5 failures per 60 seconds (30-second cooldown), and use a 64-bit `sessionId`. UDP payloads are unencrypted and intended for trusted private Wi-Fi. Logs contain no PII.
- **Git & Commit:** Remote `https://github.com/mluthfij/SecondMonitorSM-T285.git`, branch `main`, atomic & semantic commits per unit of work (`feat(mac-host): ...`, `feat(android): ...`, `test: ...`, `docs: ...`). Push only on request.
- Neither `mac-host` nor `android-app` uses heavyweight third-party dependencies.

## Review Focus

1. **UDP fragment comes randomly (*out-of-order*) or one missing package in Wi-Fi 2.4 GHz:** `FrameReassembler` must assemble random fragments correctly, and when `frameSeq` jump at previous frame incomplete, must immediately remove corrupt frame, activate `awaitingKeyframe = true`, and triggers `REQUEST_IDR` (on-throttle min 150 ms) without waiting for a long timeout.
2. **Corrupt TCP/UDP header or `length`/`fragCount` too big (invasion/noise LAN):** Parser at Swift and Java is obliged to decline `length > 65536`, `fragCount == 0`, `fragCount > MAX_FRAGMENTS`, or `fragIdx >= fragCount` without throwing OOM/crass.
3. **Wi-Fi connection disconnected or background incoming app:** `WifiLock` & `MediaCodec` clear release on `onPause`/`onDestroy`; `mac-host` restraining `CGVirtualDisplay` during Grace Period 15 seconds before releasing it; Android tries to connect with backoff `1s → 2s → 4s`.
4. **Hardware decoder LineageOS 14.1 rejects 60 fps or requires Annex-B SPS/PPS:** `H264DecoderRenderer` must detect configuration/codec failure at 60 fps and automatically request `UPDATE_PARAMS(reqFps=30)` and always add prefix `00 00 00 01` while sending `csd-0`/`csd-1` and inline SPS/PPS in keyframes.
5. **Wrong PIN / *brute-force* on LAN & UDP package of foreign IP/session:** `ControlServer` rejecting PIN incorrectly with the comparison of *constant-time*, locking IP after 5 failures in 60 seconds for 30 seconds, and `UdpVideoReceiver` remove all datagrams from which `sessionId`It doesn't match.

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

- [ ] **Step 1: Create `mac-host/Package.swift` (executable target + library target to test easily `swift test`)**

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

- [ ] **Steep 2: Write a failed test unit first on `mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift` **

Tests cover the following:
- Round-trip encode/decode `ControlFrame` (endianness big-endian, partial buffer returns `nil`, invalid magic throws, `length > 65536` throws)
- `PacketFragmenter` boundary: 1 byte, tepat 1172 byte (1 datagram), 1173 byte (2 datagram), flag `END_OF_FRAME` only on last fragment, flag `KEYFRAME` on all I-frame fragments
- `PairingCrypto`: PIN length 6 numeric digits, `verifyProof` right vs wrong vs. different nonce
- `AuthRateLimiter`: 4 failed unblocked, 5th failure blocked for 30s, 30s open again, `recordSuccess` reset counter
- `IdrThrottle`: first request allowed, second request 50 ms then rejected, 150 ms later allowed

- [ ] **Step 3: Run tests to ensure failure**

Run: `cd mac-host && swift test`
Expected: FAIL (module `RevDeskCore` has no source file).

- [ ] **Step 4: Implement `mac-host/Sources/RevDeskCore/Protocol.swift` (minimal & idiomatic)**

Use `CryptoKit.HMAC<SHA256>` for the piering, `SecRandomCopyBytes` for PIN/nonce/sessionId, and the comparison *constant-time* (XOR) for `verifyProof`Make sure. `Protocol.swift` also provides a helper. `Data` big-endian read/write and `HelloPayload` / `AuthOkPayload` / `VideoConfigPayload` / `UpdateParamsPayload` strict codec validates length & limit (`fps ∈ {30, 60}`, `bitrateKbps ∈ 1000...6000`).

- [ ] **Step 5: Run `swift test` and make sure you pass.**

Run: `cd mac-host && swift test`
Expected: PASS all tests `ProtocolTests`.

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

- [ ] **Step 1: Implement `VirtualDisplayManager.swift` via Objective-C runtime dinamis**

Use `NSClassFromString` for `CGVirtualDisplayDescriptor`, `CGVirtualDisplay`, `CGVirtualDisplayMode`, and `CGVirtualDisplaySettings`Verify every class & cellector before calling with `@convention(c)` `method_getImplementation` / `objc_msgSend` (safe on Swift 6 without crash `KVC` or `NSSelectorFromString` unchecked). Configuration `maxPixelsWide`, `maxPixelsHigh`, `sizeInMillimeters` ( physical ratio ~7 inch diagonal — `151 × 94 mm` for proportional scaling in macOS), `vendorID = 0x1A2B`, `productID = 0x0285`, `serialNum = 1`, `queue = DispatchQueue.main`, `hiDPI = false`, single mode `(width, height, refreshRate)`If one class/selector is not available, throw `VirtualDisplayError.unavailable(detail:)` in the name of failed exact.

- [ ] **Step 2: Create stub `mac-host/Sources/RevDeskHost/main.swift` while just verifying compilation**

- [ ] **Step 3: Build to verify Swift 6 compilation**

Run: `cd mac-host && swift build`
Expected: PASS without error.

- [ ] **Step 4: Verify fast `CGVirtualDisplay` on macOS 27.2.1**

Add a temporary test flag or run binary with `--probe-display` (hold 3 seconds ago stop) and verify `displayID` valid & non-zero and appear in stdout output.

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

- [ ] **Steep 1: Write a failed test `AnnexBConverterTests.swift` **

Tests test the AVCC conversion of length-prefixed (4 bytes) to Annex-B (`00 00 00 01` ), multi-NAL in one sample, invalid/truncated NAL length denied secure (return empty, not crash), and inline prepend SPS+PPS on keyframe.

- [ ] **Step 2: Run `swift test` (make sure it fails)**

Run: `cd mac-host && swift test --filter AnnexBConverterTests`
Expected: FAIL.

- [ ] **Step 3: Implementation `AnnexBConverter.swift`, `VideoEncoder.swift`, and `ScreenCaptureService.swift`**

Mandatory details at `VideoEncoder.swift` :
- `kCMVideoCodecType_H264`, `kVTCompressionPropertyKey_RealTime = kCFBooleanTrue`
- `kVTCompressionPropertyKey_AllowFrameReordering = kCFBooleanFalse`
- `kVTCompressionPropertyKey_MaxFrameDelayCount = 0`
- `kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality = kCFBooleanTrue`
- `kVTCompressionPropertyKey_ProfileLevel = kVTProfileLevel_H264_Baseline_AutoLevel`
- `kVTCompressionPropertyKey_AverageBitRate = bitrateKbps * 1000`
- `kVTCompressionPropertyKey_DataRateLimits = [bytesPerSec * 1.25, 1.0]`
- `kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration = 2.0`
- Extract SPS & PPS via `CMVideoFormatDescriptionGetH264ParameterSetAtIndex`, save at `latestSpsPps`, prepend inline before IDR every keyframe.
- `ScreenCaptureService.swift`: check `CGPreflightScreenCaptureAccess()` before start; if `false`, throw clear error with open *System Settings → Privacy & Security → Screen Recording*. Use Privacy & Security → Screen Recording*. `queueDepth = 1`, `pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`, `showsCursor = true`, `minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))`.

- [ ] **STEP 4: Run `swift test` and `swift build` **

Run: `cd mac-host && swift test && swift build`
Expected: PASS all tests & build clear.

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
- Produces: Executable CLI `mac-host/.build/debug/revdesk-host` (and `release`) with options `--port`, `--fps`, `--bitrate`, `--width`, `--height`, `--grace-seconds`, `--pin` (optional local special test; CSPRNG random default), `--probe-display`.

- [ ] **Sstep 1: Implement `UdpVideoSender.swift` **

Use BSD socket UDP (`socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)` ) to allow us to have direct control over `setsockopt`:
- `IP_TOS = 0xB8` (DSCP EF — Express Forwarding)
- `SO_SNDBUF = 131072` (128 KB)
Call `PacketFragmenter.fragment(...)` and send each datagram to `(clientIP, clientUdpPort)` without long blocking; log metric periodic (FPS, kbps, dropped send count) every 5 seconds without flooding stdout.

- [ ] **Sstep 2: Implement `ControlServer.swift` **

Use `Network.framework` (`NWListener` TCP with `parameters.tcp.noDelay = true` and `listener.service = NWListener.Service(type: "_revdesk._tcp.", txtRecord: ...)`).
Connection plots:
1. Thank `HELLO` → if any client is active, send `AUTH_FAIL(BUSY)` and close.
2. Check `AuthRateLimiter.isBlocked(ip:)` → if blocked, close.
3. Send `CHALLENGE(nonce32)`.
4. Thank `AUTH_PROOF` → `PairingCrypto.verifyProof`; if wrong, `recordFailure` + `AUTH_FAIL(BAD_PIN)`.
   5. On success, call `recordSuccess`, issue a `sessionId`, send `AUTH_OK`, save the client's IP, `udpPort` and `transportMode`, and call `onClientAuthenticated`.
   6. Handle `REQUEST_IDR` through `IdrThrottle`, validate and forward `UPDATE_PARAMS` to the encoder and capture service, respond to `PING` with `PONG`, and close cleanly on `DISCONNECT`.
7. Provide `sendVideoConfig(sps:pps:)` and `sendTcpVideoFrame(frameSeq:flags:ptsUs:data:)` (with frame drop if the previous set is still holding so that TCP fallback does not stack lag!).

- [ ] **Step 3: Implementation `HostSession.swift` & `main.swift`**

- `HostSession` restraining `CGVirtualDisplay` during `graceSeconds` (default 15s) when clients break up; if the client connects within that period, send it right away `VIDEO_CONFIG` + `forceKeyframe()` without destroying the display!
- Print startup information to terminal: Mac LAN IP address, port, PIN 6 random digits, and security alert that UDP payload is only for trusted personal Wi-Fi.
- Handle `SIGINT` / `SIGTERM` (stop capture → stop encoder → close server → virtual stop display) cleanly.

- [ ] **Step 4: Build release & loopback CLI test**

Run: `cd mac-host && swift build -c release && ./.build/release/revdesk-host --probe-display`
Expected: PASS build release, and `--probe-display` report `displayID` valid and then exiting clean.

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
  - `Protocol` (constant identical to `Protocol.swift`, `encodeControlFrame`, `readControlFrame`, `decodeUdpHeader`, `computeAuthProof`, `toAnnexB`, codec `HelloPayload`/`AuthOkPayload`/`VideoConfigPayload`/`UpdateParamsPayload`)
  - `FrameReassembler` (`init(int maxFrameBytes, int maxFragments)`, `Result feed(byte[] datagram, int length, long expectedSessionId)`, return `NONE`, `FRAME_READY` with & long internal buffer array, or `GAP_DETECTED` with `awaitingKeyframe = true` & `needsIdr = true`)
  - `android-app/test.sh` (compile + run a JVM test without downloading dependency)

- [ ] **Step 1: Write `ProtocolAndReassemblerTest.java` (zero-dep runner `main`)**

Tests cover the following:
- Vector byte-per-byte test is identical to `Protocol.swift` (TCP frame encode/decode, UDP header 28 byte, HMAC-SHA256 `computeAuthProof`)
- Random login fragment (idx 2, 0, 1) → generates `FRAME_READY` right when idx 1 comes in.
- `frameSeq` jump at previous frame → `GAP_DETECTED` + `needsIdr = true`, reject P-frame until received `KEYFRAME` whole
- Old frame (`frameSeq < lastCompletedSeq` ) ignored
- `sessionId` wrong ignored
- `fragCount == 0`, `fragCount > maxFragments`, `fragIdx >= fragCount`, and `length > maxFrameBytes` secure rejected without exception

- [ ] **Step 2: Create `android-app/test.sh` & run to make sure it fails**

Run: `bash android-app/test.sh`
Expected: FAIL (class `Protocol` and `FrameReassembler` does not exist yet).

- [ ] **Step 3: Implementation `Protocol.java` and `FrameReassembler.java`**

Preallocate a `byte[]` buffer (for example, a 512 KB maximum frame buffer) and `boolean[] receivedFlags` in `FrameReassembler` to avoid heap allocations per UDP packet and prevent GC pauses on the SM-T285 with 1.5 GB RAM.

- [ ] **Step 4: Run `android-app/test.sh` and make sure all pass**

Run: `bash android-app/test.sh`
Expected: PASS all assets.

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

- [ ] **Sstep 1: Implement `DiscoveryClient.java` **

Use `NsdManager.discoverServices("_revdesk._tcp.", PROTOCOL_DNS_SD, ...)`, resolve one-on-one with simple lines (because `NsdManager` Android 7.1 returns `FAILURE_ALREADY_ACTIVE` if calling `resolveService` parallel!), extract IPv4 host & port, clean the listener on `stop()`.

- [ ] **Sstep 2: Implement `ControlClient.java` **

- `Socket` with `setTcpNoDelay(true)`, connect timeout 5 seconds, `setSoTimeout(10000)`.
- Do the groove. `HELLO` → `CHALLENGE` → `AUTH_PROOF` → `AUTH_OK` / `AUTH_FAIL`.
- Send `PING` every 2 seconds, count RTT from `PONG`.
- Throttle `requestIdr` is at least 150 ms on the client side.
- If the mode `TCP Fallback`, forward `TCP_VIDEO_FRAME` to `FrameCallback`.
- Reconnect automatically when the socket breaks accidentally (`1000ms → 2000ms → 4000ms`), unless user presses Disconnect or `AUTH_FAIL(BAD_PIN)`.

- [ ] **Sstep 3: Implemented `UdpVideoReceiver.java` **

- `DatagramSocket(0)` with `setReceiveBufferSize(262144)` and `setTrafficClass(0xB8)`.
- Thread recipients of priority `Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)`.
- Buffer `DatagramPacket` single pre-allocated (1500 bytes), nothing `new byte[]` inside loop `receive`.
- Call `FrameReassembler.feed(...)` ; if `FRAME_READY` calls `FrameCallback.onFrame(...)` ; if `GAP_DETECTED` calls `FrameCallback.onGapDetected()`.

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
- Produces: Designed APK ready to install on `android-app/build/RevDesk-SM-T285.apk` (`minSdk 23`, `targetSdk 35`, package `com.revdesk.client`).

- [ ] **Sstep 1: Implement `H264DecoderRenderer.java` **

- Select codec hardware `video/avc` pass first `MediaCodecList(REGULAR_CODECS)` (skip `OMX.google.*` and `c2.android.*` if hardware decoder); fallback to software only if not available while reporting `isHardwareDecoder = false`.
- `MediaFormat`: `video/avc`, width/height suit `AUTH_OK`, `KEY_PRIORITY = 0`, `KEY_OPERATING_RATE = Short.MAX_VALUE` (packed `try/catch` if the old ROM codec rejects the key), `csd-0` = Annex-B SPS, `csd-1` = Annex-B PPS.
- If configuration/decode at 60 fps fails (`IllegalArgumentException` / `CodecException`), call `onRequireFpsFallback(30)`.
- `submitFrame(byte[] data, int length, long ptsUs)`: enqueue immediately into the input buffer (`dequeueInputBuffer(10_000)` → drop when full so as not to hold the receiver) and call `drainOutput()` that directly renders **only current frame** (`releaseOutputBuffer(outIdx, true)` for the last time, `false` for frames piled up.

- [ ] **Step 2: Create `AndroidManifest.xml`, resources minimal (`res/layout/activity_main.xml`, `strings.xml`, `styles.xml`) & `MainActivity.java`**

- Minimum manifest license: `INTERNET`, `ACCESS_NETWORK_STATE`, `ACCESS_WIFI_STATE`, `CHANGE_WIFI_MULTICAST_STATE`, `WAKE_LOCK`.
- Orientation default `sensorLandscape` (ideal for 1280×800 SM-T285).
- `WifiManager.WifiLock(WIFI_MODE_FULL_HIGH_PERF, "RevDesk:StreamLock")` is active during streaming, released at `onPause` / `onDestroy`.
- `FLAG_KEEP_SCREEN_ON` & *immersive sticky fullscreen*.
- Concrete panel (high contrast dark theme, easy to read on screen TFT 7"): Mac list auto-discover, form manual `IP:Port`, input PIN 6 digit, switch `UDP (Low Latency)` / `TCP Fallback`, keys `Connect`.
- Hidden HUD default pane (shown over double-map or small angle button): status, mode, codec HW/SW, FPS actual, RTT ms, drop/pat count, preset bitrate (`1.5`/`2.5`/`4.0` Mbps), FPS (`30`/`60`), and `Disconnect`.
- Do not save PIN to disk/ SharedPreferences.

- [ ] **Step 3: Create `android-app/build.sh` and build APPK signed**

Pipeline uses verified toolchain on this Mac:
1. `JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"`
2. `aapt2 compile` + `aapt2 link` (`platforms/android-35/android.jar`, `--min-sdk-version 23`, `--target-sdk-version 35`, generate `R.java`)
3. `javac --release 8` all Java + `R.java`
4. `d8 --min-api 23` → `classes.dex`
5. Enter `classes.dex` to APK via `zip`
6. `zipalign -f -p 4`
7. `apksigner sign --ks ~/.android/debug.keystore --ks-pass pass:android --key-pass pass:android`
8. Verify signature with `apksigner verify --verbose`.

- [ ] **Step 4: Run `bash android-app/build.sh` and check the size and verification of APK**

Run: `bash android-app/build.sh && ls -lh android-app/build/RevDesk-SM-T285.apk`
Expected: PASS `apksigner verify` and APK files formed (light target < 200 KB).

- [ ] **Step 5: Commit atomik**

```bash
git add android-app/AndroidManifest.xml android-app/build.sh android-app/res/ android-app/src/main/java/com/revdesk/client/H264DecoderRenderer.java android-app/src/main/java/com/revdesk/client/MainActivity.java
git commit -m "feat(android): add MediaCodec SurfaceView decoder, fullscreen HUD, and APK build script"
```

---

### Task 8: Verify End-to-End, SM-T285 Test Guide & Documentation

**Files:**
- Create: `README.md`

**Interfaces:**
- Produces: Complete English usage documentation (Build `mac-host` & APK, permission *Screen Recording* macOS, APK installation to SM-T285 via `adb`, tips Wi-Fi 2.4 GHz to minimal latency, and the *stopwatch glass-to-glass latency test* guide.

- [ ] **Step 1: Run all test suites and build both components**

Run: `cd mac-host && swift test && swift build -c release && cd .. && bash android-app/test.sh && bash android-app/build.sh`
Expected: all PASS tests and both artifacts (`revdesk-host` & `RevDesk-SM-T285.apk`) are ready to be used.

- [ ] **Step 2: Smoke test loopback `mac-host` with small Python/Swift client (verified handshake HMAC, `VIDEO_CONFIG`, and clean shutdown)**

Run `revdesk-host --pin 123456 --port 47999` (if permission *Screen Recording* is active, SPS/PPS verification and stream frame H.264 is not enabled; if permission is not enabled, make sure instruction messages appear clearly without crash). Make sure there are no orphans left and virtual display is missing clean when `SIGTERM` .

- [ ] **Step 3: Write `README.md` Short English & scannable**

Include:
- Succinct architecture & realistic expectations Wi-Fi 2.4 GHz (~25–60 ms).
- How to run `mac-host` + activates the *Screen Recording* clearance.
- Way to install APK to SM-T285 (`~/Library/Android/sdk/platform-tools/adb install -r android-app/build/RevDesk-SM-T285.apk` ).
- How to connect without wires (auto-discovery or IP manual + PIN 6 digits).
- Checklist the real test at SM-T285 (glass-to-glass camera), test 30 minutes, TCP/30 fps, react Wi-Fi).
- Security records: special personal trusted Wi-Fi LAN.

- [ ] **Step 4: Commit atomik**

```bash
git add README.md
git commit -m "docs: add setup, Wi-Fi tuning, and SM-T285 verification guide"
```

- [ ] **Step 5: Check `git status` and `git log --oneline`, then share the results for verification on the SM-T285.**

Do not perform an automatic `git push` unless requested user.
