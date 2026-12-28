# Akses Lintas Jaringan & Remote RevDesk Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use `superpowers:subagent-driven-development` (recommended) or `superpowers:executing-plans` to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Membuat RevDesk dapat dipakai lintas subnet lokal maupun jarak jauh antar negara (nol biaya VPS via ZeroTier v1.12.x, kompatibel pula dengan WireGuard) lengkap dengan daftar IP VPN, host tersimpan, profil bandwidth/timeout WAN, dan penguatan pairing secret.

**Architecture:** Transport jarak jauh tetap memakai ZeroTier/WireGuard sebagai lapisan E2EE & NAT traversal (nol dependensi kripto baru di RevDesk). Di sisi Mac (`RevDeskCore`, `RevDeskHostLib`, `RevDeskHost`, `RevDeskApp`), kita menambahkan klasifikasi IP VPN/IPv6, flag/mode `remoteMode` (timeout 12 dtk, inflight TCP 192 KB, rate limit ketat, `15 fps` / `500 kbps`), serta dukungan passphrase panjang opsional (`REVDESK_SECRET`). Di sisi Android (`android-app`), kita menambahkan `SavedHostsStore`, normalisasi IPv6/hostname, peringatan IP publik non-privat, pilihan `15 fps` & `500 kbps`/`1 Mbps`, dan mode Remote dengan timeout/reconnect lebih toleran.

**Tech Stack:** Swift 6.4.4 (Swift 5 language mode, `Network`, `CryptoKit`, `AppKit`), Java 8 (`android-app`, SDK CLI `aapt2`/`javac`/`d8`/`zipalign`/`apksigner`, `minSdk 23`, `targetSdk 35`), ZeroTier One `v1.12.x` (API 25) / WireGuard resmi (API 24+).

**Spec:** [docs/superpowers/specs/2026-12-24-remote-cross-network-design.md](../specs/2026-12-24-remote-cross-network-design.md)

## Global Constraints
- Nol third-party dependency baru di `mac-host` maupun `android-app`.
- Tanpa sewa VPS untuk baseline utama; wajib kompatibel dengan SM-T285 (**Android 7.1.2 / API 25**).
- PIN maupun secret **tidak pernah** disimpan ke disk, `SharedPreferences`, atau log.
- Wire protocol v1 tetap backward-compatible (tidak mengubah framing TCP/UDP maupun `HELLO`/`AUTH_OK`).
- Setiap perubahan logika murni wajib mengikuti siklus TDD (failing test → implementasi minimal → green → commit atomik).

## Review Focus
1. **IPv6 literal & normalisasi:** input `[fd00::1]` maupun `fd00::1` pada `hostInput` / `SavedHostsStore` harus terhubung dan tersimpan konsisten tanpa merusak parsing port.
2. **Passphrase edge case:** secret panjang dengan spasi/Unicode valid (≤ 128 byte UTF-8) vs karakter kontrol (`\n`, `\0`) atau panjang 7–11 karakter (bukan PIN 6 digit dan terlalu pendek untuk passphrase) harus ditolak konsisten di Swift dan Java.
3. **Klasifikasi alamat non-privat:** IP CGNAT `100.64.0.0/10` (Tailscale/CGNAT), ZeroTier RFC1918, `fc00::/7`, dan `fe80::/10` tidak boleh memicu false alarm "IP publik"; sedangkan IP publik seperti `1.1.1.1` atau `203.0.113.5` wajib memicu peringatan kuning di UI.
4. **Kompatibilitas dengan host lama:** meminta `15 fps` atau `500 kbps` ke host lama tidak boleh memutus koneksi (host lama tetap fallback ke `defaultFps`/`defaultBitrateKbps`).
5. **Privasi secret di CLI & Android:** `REVDESK_SECRET` / `pinInput` tidak bocor ke log error, `SavedHostsStore`, atau `onSaveInstanceState` (`saveEnabled="false"` tetap aktif).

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
  - `PairingCrypto.isValidSecret(_ secret: String) -> Bool` (6 digit ASCII **atau** 12–128 byte UTF-8 tanpa karakter kontrol)
  - `AddressClassifier.Kind` (`.lan`, `.vpn`, `.loopback`, `.publicAddr`, `.hostname`)
  - `AddressClassifier.classify(interface: String?, address: String) -> Kind`
  - `AddressClassifier.isPrivateOrOverlay(_ host: String) -> Bool`

- [ ] **Step 1: Tulis unit test gagal di `RemoteSupportTests.swift` dan perbarui test validasi bitrate/fps**
  - Uji `isValidSecret`: `"123456"` valid; `"1234567"` invalid; 12–128 byte valid; `> 128` byte invalid; mengandung `\n`/`\0` invalid.
  - Uji `AddressClassifier`: `192.168.1.7` (lan), `100.64.5.1` (vpn), `utun3` (vpn), `zt0` (vpn), `fd00::1` (vpn), `fe80::1` (lan/link-local privat), `1.1.1.1` / `203.0.113.5` (publicAddr), `macbook.local` (hostname).
  - Uji `UpdateParamsPayload(fps: 15, bitrateKbps: 500).validated()` lolos; `fps: 10` dan `bitrateKbps: 499` gagal.
- [ ] **Step 2: Jalankan `cd mac-host && swift test --filter RemoteSupportTests` → pastikan gagal (RED).**
- [ ] **Step 3: Implementasi `AddressClassifier.swift` dan perubahan minimal di `Protocol.swift`.**
- [ ] **Step 4: Jalankan `cd mac-host && swift test` → pastikan seluruh test lulus (GREEN).**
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
- Consumes: `AddressClassifier`, `PairingCrypto.isValidSecret` dari Task 1.
- Produces:
  - `NetworkInfo.allAddresses() -> [ClassifiedAddress]` (`name`, `address`, `kind`, `isIPv6`) sambil mempertahankan `lanAddresses()`.
  - `HostConfiguration.remoteMode: Bool` (default `false`).
  - `ControlServer` parameter `remoteMode: Bool` (timeout 12 dtk, handshake 20 dtk, `maxTcpInflightBytes = 192 KB`, rate limiter 3 gagal/60 dtk → 120 dtk saat `remoteMode == true`).
  - CLI `--remote`, `--secret TEKS`, env `REVDESK_SECRET` (prioritas `--secret` > `REVDESK_SECRET` > acak 6 digit; tolak nilai invalid tanpa mencetak nilainya ke stderr).

- [ ] **Step 1: Tambah unit test di `RemoteSupportTests.swift` untuk kebijakan `ControlServer.Policy.forMode(remote:)` (timeout, inflight limit, rate limit).**
- [ ] **Step 2: Jalankan `swift test` → RED.**
- [ ] **Step 3: Implementasi `NetworkInfo.allAddresses()`, `ControlServer.Policy`, wiring `HostSession.remoteMode`, opsi CLI `--remote`/`--secret`/`REVDESK_SECRET` (termasuk default `30 fps`, `1000 kbps` pada `--remote`), serta tampilan IP VPN/IPv6, switch Mode Remote, dan input secret di `RevDesk.app`.**
- [ ] **Step 4: Jalankan `cd mac-host && swift test && swift build -c release --product revdesk-host && bash build-app.sh` → GREEN.**
- [ ] **Step 5: Commit** `feat(mac-host): expose VPN/IPv6 addresses and add remote WAN mode`.

---

### Task 3: Android Core — `SavedHostsStore`, `Protocol`, & `ControlClient` Mode Remote (TDD)
**Files:**
- Create: `android-app/src/main/java/com/revdesk/client/SavedHostsStore.java` (model + serialisasi murni, tanpa `android.*` pada helper static sehingga bisa dites JVM)
- Modify: `android-app/src/main/java/com/revdesk/client/Protocol.java`
- Modify: `android-app/src/main/java/com/revdesk/client/ControlClient.java`
- Modify: `android-app/src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java`
- Modify: `android-app/src/test/java/com/revdesk/client/ClientLoopbackTest.java`
- Create: `android-app/src/test/java/com/revdesk/client/SavedHostsTest.java`
- Modify: `android-app/test.sh`

**Interfaces:**
- Produces:
  - `Protocol.MIN_BITRATE_KBPS = 500`
  - `Protocol.isValidSecret(String secret)` (parity byte-for-byte dengan Swift)
  - `Protocol.isPrivateOrOverlayAddress(String host)` (RFC1918, loopback, link-local, CGNAT `100.64.0.0/10`, IPv6 ULA/link-local)
  - `Protocol.normalizeHost(String raw)` (strip `[...]` pada IPv6 literal + trim)
  - `SavedHostsStore.Entry` (`label`, `host`, `port`, `remotePreset`) + `serialize`/`deserialize`/`upsert` (maks. 10 entri, dedup `host+port`, tanpa field PIN/secret)
  - Overload `ControlClient.connect(..., boolean audioCap, boolean remoteMode, Listener listener)` (timeout 12 dtk, handshake 20 dtk, connect 10 dtk, ping 2 dtk, backoff `1/2/4/8 dtk` saat `remoteMode == true`)

- [ ] **Step 1: Tulis unit test gagal di `SavedHostsTest.java`, `ProtocolAndReassemblerTest.java`, dan skenario loopback passphrase + remote timeout di `ClientLoopbackTest.java`.**
- [ ] **Step 2: Jalankan `bash android-app/test.sh` → RED.**
- [ ] **Step 3: Implementasi `SavedHostsStore.java`, pembaruan `Protocol.java`, dan `ControlClient.java`.**
- [ ] **Step 4: Jalankan `bash android-app/test.sh` → GREEN (`-Xlint:all -Werror`).**
- [ ] **Step 5: Commit** `feat(android): add saved hosts, remote timeouts, and passphrase pairing`.

---

### Task 4: Android UI — Host Tersimpan, Preset WAN, & Peringatan IP Publik
**Files:**
- Modify: `android-app/res/layout/activity_main.xml`
- Modify: `android-app/res/values/strings.xml`
- Modify: `android-app/src/main/java/com/revdesk/client/MainActivity.java`

- [ ] **Step 1: Tambah UI di `activity_main.xml` & `strings.xml`:**
  - Daftar **Host Tersimpan** (ketuk isi otomatis, tekan lama hapus) + tombol **Simpan host** di kolom kiri panel sambung.
  - Checkbox **Mode Remote (jaringan berbeda / VPN)** di kolom kanan (mengatur preset awal `30 fps`, `1 Mbps`, `TCP`, `audio mati` saat dinyalakan, serta mengubah `pinInput` agar menerima passphrase ≥ 12 karakter, `saveEnabled="false"` tetap aktif).
  - Radio button **15 fps** dan bitrate **500 kbps / 1 Mbps** (bersama pilihan lama).
  - `TextView` peringatan kuning `publicIpWarning` (tampil saat `!Protocol.isPrivateOrOverlayAddress(host)`).
- [ ] **Step 2: Wiring di `MainActivity.java`:**
  - Persistensi `SharedPreferences` untuk daftar host tersimpan & preference `remote_mode` (tidak pernah menyimpan PIN/secret).
  - Naikkan `UDP_SILENCE_FALLBACK_NS` menjadi `6_000_000_000L` saat `request.remoteMode == true`.
  - Pastikan `hudFps` / `hudBitrate` dapat memutar opsi `15 ↔ 30 ↔ 60 fps` dan `500 / 1000 / 1500 / 2500 / 4000 kbps`.
- [ ] **Step 3: Jalankan `bash android-app/build.sh` dan pastikan APK terverifikasi v1/v2/v3 tanpa warning.**
- [ ] **Step 4: Commit** `feat(android): add saved hosts list, WAN presets, and public IP warning`.

---

### Task 5: Dokumentasi Setup ZeroTier (API 25) / WireGuard & Uji Lapangan
**Files:**
- Modify: `README.md`
- Modify: `docs/superpowers/specs/2026-12-24-remote-cross-network-design.md` (status setelah selesai)

- [ ] **Step 1: Tambahkan bagian "Memakai dari Jaringan Berbeda (Remote)" di `README.md`:**
  - Langkah setup lintas subnet lokal (manual IP / Host Tersimpan).
  - Langkah setup **ZeroTier Personal** (gratis s/d 10 perangkat) di Mac dan **ZeroTier One v1.12.x** di SM-T285 (termasuk catatan risiko rilis lama API 25).
  - Alternatif **WireGuard resmi** (didukung penuh Android 7.0 / API 24+) bila router/ISP mendukung IPv6/IP publik atau bila memakai VPS sendiri.
  - Checklist uji nyata: Mac di Wi-Fi rumah ↔ SM-T285 di hotspot 4G/5G HP, cek koneksi via Host Tersimpan + secret panjang, cek `15/30 fps` & `500–1000 kbps`, cek reconnect & peringatan IP publik.
- [ ] **Step 2: Jalankan seluruh suite (`cd mac-host && swift test` dan `bash android-app/test.sh`), build kedua sisi, pasang APK di SM-T285.**
- [ ] **Step 3: Commit** `docs: add cross-network ZeroTier and WireGuard setup guide`.
