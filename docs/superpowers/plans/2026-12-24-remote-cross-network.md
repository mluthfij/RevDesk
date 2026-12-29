# Cross Access Network & Remote RevDesk Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use `superpowers:subagent-driven-development` (recommended) or `superpowers:executing-plans` to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Allowing RevDesk to use both local subnet cross and long distance between countries (zero VPS costs via ZeroTier v1.12.x, compatible with WireGuard) complete with the VPN IP list, stored hosts, bandwidth/timeout WAN profiles, and the strengthening of piering secret.

**Architecture:** Remote transport remains using ZeroTier/WireGuard as a layer of E2EE & NAT traversal (no new crypto dependency in RevDesk). On Mac's side (`RevDeskCore`, `RevDeskHostLib`, `RevDeskHost`, `RevDeskApp`), we add VPN/IPv6 IP classification, flag/mode `remoteMode` (timeout 12 s, inflight TCP 192 KB, rate limit tight, `15 fps` / `500 kbps`), as well as optional long passphrase support (`REVDESK_SECRET`On the Android side.`android-app`), we add `SavedHostsStore`, normalization IPv6/hostname, non-privat public IP warning, option `15 fps` & `500 kbps`/`1 Mbps`, and Remote mode with timeout/reconnect is more tolerant.

**Tech Stack:** Swift 6.4.4 (Swift 5 language mode, `Network`, `CryptoKit`, `AppKit`), Java 8 (`android-app`, SDK CLI `aapt2`/`javac`/`d8`/`zipalign`/`apksigner`, `minSdk 23`, `targetSdk 35`), ZeroTier One `v1.12.x` (API 25) / WireGuard resmi (API 24+).

**Spec:** [docs/superpowers/specs/2026-12-24-remote-cross-network-design.md](../specs/2026-12-24-remote-cross-network-design.md)

## Global Constraints
- Zero third-party new dependency at `mac-host` as well as `android-app`.
- Without rent VPS for main baseline; mandatory compatible with SM-T285 (**Android 7.1.2 / API 25**).
- PIN and secret **never** saved to disk, `SharedPreferences`, or log.
- Wire protocol v1 remains backwards-compatible (does not change TCP/UDP or `HELLO`/`AUTH_OK`).
- Every pure logic change must follow the TDD cycle (failing test → minimal implementation → green → atomic commit).

## Review Focus
1. **IPv6 literal & normalization:** input `[fd00::1]` nor `fd00::1` on `hostInput` / `SavedHostsStore` must be connected and stored consistently without damaging parsing port.
2. **Passphrase edge cases:** Accept long secrets containing spaces or Unicode (up to 128 UTF-8 bytes). Reject control characters such as `\n` or `\0`, and lengths of 7–11 characters, consistently in Swift and Java.
3. **Non-private address classification:** IP CGNAT `100.64.0.0/10` (Tailscale/CGNAT), ZeroTier RFC1918, `fc00::/7`, and `fe80::/10` must not trigger the false " Public IP" alarm; whereas public IP is like `1.1.1.1` or `203.0.113.5` it's mandatory to trigger a yellow alert at the UI.
4. **Compatibility with old hosts:** request `15 fps` or `500 kbps` to the old host must not disconnect (oldhost still fallback to `defaultFps`/`defaultBitrateKbps`).
5. **Secret handling in the CLI and on Android:** `REVDESK_SECRET` / `pinInput` not leaking to log error, `SavedHostsStore`, or `onSaveInstanceState` (`saveEnabled="false"` stay active).

---

### Task 1: Swift Core — `AddressClassifier`, `isValidSecret`, & Profil WAN (TDD)
**Files:**
- Modify: `mac-host/Sources/RevDeskCore/Protocol.swift`
- Create: `mac-host/Sources/RevDeskCore/AddressClassifier.swift`
- Create: `mac-host/Tests/RevDeskCoreTests/RemoteSupportTests.swift`
- Modify: `mac-host/Tests/RevDeskCoreTests/ProtocolTests.swift`

**Interfaces:**
- Produces:
  - `ProtocolConstants.validFps = [15, 30, 60]`
  - `ProtocolConstants.bitrateRangeKbps = 500...6_000`
  - `PairingCrypto.isValidSecret(_ secret: String) -> Bool` (6 digit ASCII **or** 12,128 bytes UTF-8 without control characters)
  - `AddressClassifier.Kind` (`.lan`, `.vpn`, `.loopback`, `.publicAddr`, `.hostname`)
  - `AddressClassifier.classify(interface: String?, address: String) -> Kind`
  - `AddressClassifier.isPrivateOrOverlay(_ host: String) -> Bool`

- [ ] **Step 1: Write test unit failed at `RemoteSupportTests.swift` and update bitrate/fps** validation tests
  - Test `isValidSecret`: `"123456"` valid; `"1234567"` invalid; 12–128 byte valid; `> 128` invalid byte; contains `\n`/`\0` invalid.
  - Test `AddressClassifier`: `192.168.1.7` (lan), `100.64.5.1` (vpn), `utun3` (vpn), `zt0` (vpn), `fd00::1` (vpn), `fe80::1` (lan/link-local privat), `1.1.1.1` / `203.0.113.5` (publicAddr), `macbook.local` (hostname).
  - Test `UpdateParamsPayload(fps: 15, bitrateKbps: 500).validated()` escaped; `fps: 10` and `bitrateKbps: 499` failed.
- [ ] **Step 2: Run `cd mac-host && swift test --filter RemoteSupportTests` → make sure (RED) fails.**
- [ ] **Step 3: Implementation `AddressClassifier.swift` and minimal change in `Protocol.swift`.**
- [ ] **Step 4: Run `cd mac-host && swift test` → Make sure the entire test passes (GREEN).**
- [ ] **Step 5: Commit** `feat(mac-core): add WAN bitrate/fps bounds, passphrase validation, and address classifier`.

---

### Task 2: Mac Host — `NetworkInfo` VPN/IPv6, `remoteMode`, CLI `--remote`/`--secret`, & `RevDesk.app`
**Files:**
- Modify: `mac-host/Sources/RevDeskHostLib/NetworkInfo.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/ControlServer.swift`
- Modify: `mac-host/Sources/RevDeskHostLib/HostSession.swift`
- Modify: `mac-host/Sources/RevDeskHost/main.swift`
- Modify: `mac-host/Sources/RevDeskApp/HostController.swift`
- Modify: `mac-host/Sources/RevDeskApp/PopoverViewController.swift`

**Interfaces:**
- Consumes: `AddressClassifier`, `PairingCrypto.isValidSecret` from Task 1.
- Produces:
  - `NetworkInfo.allAddresses() -> [ClassifiedAddress]` (`name`, `address`, `kind`, `isIPv6`) while maintaining `lanAddresses()`.
  - `HostConfiguration.remoteMode: Bool` (default `false`).
  - `ControlServer` parameter `remoteMode: Bool` (timeout 12 s, handshake 20 dtk, `maxTcpInflightBytes = 192 KB` , rate limiter 3 failed/60 dtk → 120 dtk during `remoteMode == true` ).
  - CLI `--remote`, `--secret TEKS`, env `REVDESK_SECRET` (priority `--secret` > `REVDESK_SECRET` > randomly 6 digits; reject invalid values without printing their value to stderr).

- [ ] **Step 1: Add unit test on `RemoteSupportTests.swift` for policy. `ControlServer.Policy.forMode(remote:)` (timeout, inflight limit, rate limit).**
- [ ] **Step 2: Run `swift test` → RED.**
- [ ] **Step 3: Implementation `NetworkInfo.allAddresses()`, `ControlServer.Policy`, wiring `HostSession.remoteMode`, opsi CLI `--remote`/`--secret`/`REVDESK_SECRET` (including defaults `30 fps`, `1000 kbps` on `--remote`), as well as the VPN/IPv6 IP view, Remote Mode switch, and secret input in `RevDesk.app`.**
- [ ] **Step 4: Run `cd mac-host && swift test && swift build -c release --product revdesk-host && bash build-app.sh` → GREEN.**
- [ ] **Step 5: Commit** `feat(mac-host): expose VPN/IPv6 addresses and add remote WAN mode`.

---

### Task 3: Android Core — `SavedHostsStore`, `Protocol`, & `ControlClient` Mode Remote (TDD)
**Files:**
- Create: `android-app/src/main/java/com/revdesk/client/SavedHostsStore.java` (purify + serialization model, without `android.*` on static helper so that it can be tested JVM)
- Modify: `android-app/src/main/java/com/revdesk/client/Protocol.java`
- Modify: `android-app/src/main/java/com/revdesk/client/ControlClient.java`
- Modify: `android-app/src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java`
- Modify: `android-app/src/test/java/com/revdesk/client/ClientLoopbackTest.java`
- Create: `android-app/src/test/java/com/revdesk/client/SavedHostsTest.java`
- Modify: `android-app/test.sh`

**Interfaces:**
- Produces:
  - `Protocol.MIN_BITRATE_KBPS = 500`
  - `Protocol.isValidSecret(String secret)` (parity byte-for-byte with Swift)
  - `Protocol.isPrivateOrOverlayAddress(String host)` (RFC1918, loopback, link-local, CGNAT `100.64.0.0/10`, IPv6 ULA/link-local)
  - `Protocol.normalizeHost(String raw)` (strip `[...]` around an IPv6 literal + trim)
  - `SavedHostsStore.Entry` (`label`, `host`, `port`, `remotePreset`) + `serialize`/`deserialize`/`upsert` (maks. 10 entri, dedup `host+port`, without PIN/Secret field)
  - Overload `ControlClient.connect(..., boolean audioCap, boolean remoteMode, Listener listener)` (timeout 12 s, handshake 20 dk, connect 10 dtk, ping 2 dtk, backoff `1/2/4/8 dtk` when `remoteMode == true`)

- [ ] **Step 1: Write test unit failed at `SavedHostsTest.java`, `ProtocolAndReassemblerTest.java`, and loopback passphrase scenarios + remote timeout on `ClientLoopbackTest.java`.**
- [ ] **Step 2: Run `bash android-app/test.sh` → RED.**
- [ ] **Step 3: Implementation `SavedHostsStore.java`, update `Protocol.java`, and `ControlClient.java`.**
- [ ] **Step 4: Run `bash android-app/test.sh` → GREEN (`-Xlint:all -Werror`).**
- [ ] **Step 5: Commit** `feat(android): add saved hosts, remote timeouts, and passphrase pairing`.

---

### Task 4: Android UI ◯ Saved Host, WAN Preset, & Public IP Warning
**Files:**
- Modify: `android-app/res/layout/activity_main.xml`
- Modify: `android-app/res/values/strings.xml`
- Modify: `android-app/src/main/java/com/revdesk/client/MainActivity.java`

- [ ] **Step 1: Add UI in `activity_main.xml` & `strings.xml`:**
  - List **Saved Host** (knock auto-setting, press old delete) + key **Save host** in the left column of the dial panel.
  - Checkbox **Remote Mode (rare network / VPN)** in the right column (set preset `30 fps`, `1 Mbps`, `TCP`, `audio off` on turn on, and change `pinInput` in order to receive a passphrase 12 characters, `saveEnabled="false"` stay active).
  - Radio button **15 fps** and bitrate **500 kbps / 1 Mbps** It's an old choice.
  - `TextView` yellow warning `publicIpWarning` (show time `!Protocol.isPrivateOrOverlayAddress(host)`).
- [ ] **Step 2: Wire up `MainActivity.java`:**
  - Persistency of `SharedPreferences` for host list stored & preference `remote_mode` (never save PIN/secret).
  - Pull up. `UDP_SILENCE_FALLBACK_NS` be `6_000_000_000L` when `request.remoteMode == true`.
  - Make sure `hudFps` / `hudBitrate` can play options `15 ↔ 30 ↔ 60 fps` and `500 / 1000 / 1500 / 2500 / 4000 kbps`.
- [ ] **Step 3: Run `bash android-app/build.sh` and make sure apK is verified v1/v2/v3 without warning.**
- [ ] **Step 4: Commit** `feat(android): add saved hosts list, WAN presets, and public IP warning`.

---

### Task 5: Documentation Setup ZeroTier (API 25) / WireGuard & Field Test
**Files:**
- Modify: `README.md`
- Modify: `docs/superpowers/specs/2026-12-24-remote-cross-network-design.md` (after completion)

- [ ] **Step 1: Add the "Using From Different Network" section in `README.md`:**
  - Steps of local subnet cross setup (manual IP / Saved Host).
  - Step setup. **ZeroTier Personal** (free up to 10 devices) on Mac and **ZeroTier One v1.12.x** in SM-T285 (including old API release risk records).
  - Alternatif **WireGuard is official.** (full support of Android 7.0 / 24+ API) if router/ISP supports public IPv6/IP or if using VPS itself.
  - Real test checklist: Mac in home Wi-Fi SM-T285 on hotspot 4G/5GPP, check connection via Stored Host + secret length, check `15/30 fps` & `500–1000 kbps`, check connect & public IP warning.
- [ ] **Step 2: Run all suites (`cd mac-host && swift test` and `bash android-app/test.sh`), build both sides, install APK in SM-T285.**
- [ ] **Step 3: Commit** `docs: add cross-network ZeroTier and WireGuard setup guide`.
