# Desain Sistem: Akses Lintas Jaringan & Remote (Antar Subnet / Antar Negara) RevDesk

Tanggal: 2026-12-24
Status: Diimplementasikan (2026-12-24), menunggu uji lapangan lintas jaringan oleh pengguna
Relasi: Melengkapi [2026-12-23-sm-t285-second-monitor-design.md](2026-12-23-sm-t285-second-monitor-design.md) dan [2026-12-24-audio-streaming-design.md](2026-12-24-audio-streaming-design.md)
Target Perangkat:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1.2, API 25), RAM 1.5 GB, Wi-Fi 2.4 GHz (`802.11 b/g/n`)

---

## 1. Tujuan, Realitas Teknis & Keputusan Produk

Memungkinkan **RevDesk** dipakai dari **jaringan yang berbeda** — mencakup:
1. **Lintas subnet/VLAN lokal** (mis. Mac di 5 GHz/LAN, tablet di 2.4 GHz/guest subnet tempat mDNS Bonjour tidak tembus).
2. **Jarak jauh lewat internet, bahkan antar negara** (hotspot seluler, Wi-Fi hotel/kafe/kantor).

**Keputusan yang disetujui:**
- **Tanpa sewa VPS (nol biaya server) sebagai baseline utama:** menggunakan **ZeroTier Personal** (gratis s/d 10 perangkat pribadi, 1 jaringan, *NAT traversal* otomatis + fallback relay global + enkripsi E2EE).
- **Kompatibilitas perangkat SM-T285 (Android 7.1.2 / API 25):**
  - Aplikasi resmi **Tailscale** dan **NetBird** terbaru sudah mewajibkan Android 8.0 (API 26+) → **tidak didukung** di API 25.
  - Di SM-T285, gunakan **ZeroTier One v1.12.x** (mendukung API 21–25). *(Catatan risiko: v1.12.x adalah rilis lama tanpa patch terbaru; rilis v1.14+/v1.16+ sudah naik ke API 26+.)*
  - Jalur peningkatan jangka panjang (opsional, bila suatu saat memakai server kecil atau router ber-IP publik/IPv6): **WireGuard resmi** masih mendukung penuh **Android 7.0 (API 24+)** dan tetap menerima update keamanan terbaru. Desain di RevDesk ini kompatibel dengan **keduanya** (ZeroTier maupun WireGuard).
- **Ekspektasi latensi antar negara:**
  - RTT jaringan antar negara umumnya **60–250+ ms**, ditambah **~45 ms** decode SM-T285 → total realistis **~120–300 ms** *glass-to-glass*.
  - Nyaman untuk baca dokumen, terminal, dashboard, dan kontrol ringan — bukan untuk kerja cepat/gaming. Karena itu mode **Remote/WAN** harus mengutamakan kestabilan (bitrate rendah, fps 15/30, timeout lebih longgar, TCP sebagai opsi utama saat UDP terhambat relay).
- **Nol dependensi pihak ketiga baru** di Mac maupun Android (tidak menanam STUN/WebRTC/TLS kustom di dalam binary RevDesk).

---

## 2. Arsitektur Jaringan & Alur Koneksi

```text
Skenario A — Beda subnet lokal (routing IP langsung)
  Mac (192.168.10.7) ◄────── TCP 47910 + UDP (routing router) ──────► SM-T285 (192.168.20.24)
  (tanpa mDNS Bonjour; tablet pilih Host Tersimpan / isi IP manual)

Skenario B — Beda jaringan / antar negara (ZeroTier atau WireGuard)
  Mac (10.147.x.x / fd..) ◄══ Tunnel E2EE (P2P UDP / Relay) ══► SM-T285 (10.147.x.y / fd..)
                                    │
                  Di dalam tunnel: RevDesk berjalan normal
                  (TCP 47910 kontrol/fallback + UDP video/audio)
                  • Mode Remote/WAN: bitrate 500–1000 kbps, 15/30 fps,
                    heartbeat timeout 12 dtk, audio default mati.
```

### Perubahan Komponen

| Komponen | Lokasi | Perubahan |
|---|---|---|
| `NetworkInfo` | `mac-host/Sources/RevDeskHostLib/NetworkInfo.swift` | Tambah `NetworkAddress` terklasifikasi: `lan` (IPv4 non-tunnel), `vpn` (IPv4/IPv6 dari interface `utun*`, `zt*`, `feth*`, atau rentang CGNAT `100.64.0.0/10` / ZeroTier / ULA `fc00::/7`), dan `ipv6`. `lanAddresses()` tetap dipertahankan agar kompatibel. |
| `RevDeskCore` (`Protocol.swift`) | `mac-host/Sources/RevDeskCore/Protocol.swift` | Perluas `validFps` menjadi `[15, 30, 60]`, `bitrateRangeKbps` menjadi `500...6_000`. Tambah helper `PairingCrypto.isValidSecret(_:)` (menerima PIN 6 digit **atau** passphrase ≥ 12 karakter, maks. 128 byte UTF-8) tanpa merusak format wire `HMAC-SHA256(secret, nonce \|\| "revdesk-v1")`. Tambah klasifikasi murni `AddressClassifier.isPrivateOrOverlay(_:)` untuk mendeteksi IP publik/tak dikenal (bukan RFC1918, loopback, link-local, CGNAT `100.64.0.0/10`, atau ULA `fc00::/7`). |
| `ControlServer` & `HostSession` | `mac-host/Sources/RevDeskHostLib/{ControlServer,HostSession}.swift` | Tambah flag/konfigurasi `remoteMode: Bool` (default `false`). Saat `remoteMode == true`: `staleAfterNs = 12_000_000_000` (12 dtk, vs 4 dtk di LAN), `handshakeTimeoutNs = 20_000_000_000` (20 dtk), `maxTcpInflightBytes = 192 * 1_024` (agar tidak terus drop keyframe pada RTT tinggi), dan rate limiter lebih ketat (3 gagal/60 dtk → blokir 120 dtk). |
| `CLI` & `RevDeskApp` | `mac-host/Sources/RevDeskHost/main.swift`, `Sources/RevDeskApp/{HostController,PopoverViewController}.swift` | CLI tambah `--remote` (mengaktifkan timeout WAN + bitrate default `1000 kbps` + `30 fps` bila tidak diset eksplisit) dan `--secret TEKS` (atau env `REVDESK_SECRET` agar tidak muncul di riwayat shell/argumen `ps`). Menu bar `RevDesk.app` menampilkan daftar alamat **LAN** dan **VPN/Remote** (ZeroTier/WireGuard) terpisah dengan tombol salin masing-masing, serta switch **Mode Remote (WAN)** dan dialog **Kunci pairing (opsional)**. |
| `Protocol.java` & `ControlClient.java` | `android-app/src/main/java/com/revdesk/client/{Protocol,ControlClient}.java` | Sinkronkan `MIN_BITRATE_KBPS = 500`, `isValidSecret`, `isPrivateOrOverlayAddress`, serta parameter `remoteMode` (timeout `DEAD_AFTER_NS = 12s`, `HANDSHAKE_TIMEOUT_NS = 20s`, `CONNECT_TIMEOUT_MS = 10_000`, `PING_INTERVAL_MS = 2_000`, backoff `1/2/4/8 dtk`). |
| `SavedHostsStore.java` | `android-app/src/main/java/com/revdesk/client/SavedHostsStore.java` (baru) | Penyimpanan ringan berbasis `SharedPreferences` (format baris/JSON sederhana tanpa dependensi) untuk daftar host favorit: `label`, `host` (IPv4, IPv6, atau hostname DNS), `port`, `remotePreset` (bool). **PIN/secret tidak pernah disimpan ke disk.** Maks. 10 entri. |
| `MainActivity.java`, `activity_main.xml`, `strings.xml` | `android-app/` | Tambah daftar **Host Tersimpan** (ketuk isi otomatis, tekan lama hapus, tombol **Simpan host**), pilihan **15 fps** dan bitrate **500 kbps / 1 Mbps** (selain 1,5 / 2,5 / 4 Mbps), toggle **Mode Remote (WAN)** (mengaktifkan timeout lebih longgar + default `30 fps`, `1 Mbps`, TCP, audio mati, dan mengizinkan input passphrase > 6 karakter), serta banner peringatan jika alamat tujuan terdeteksi bukan LAN/VPN privat. |
| `UdpVideoSender` & `UdpVideoReceiver` | `mac-host/` & `android-app/` | Verifikasi parsing alamat IPv6 literal (`[fe80::...]` / `[fd00::...]`) dan `InetAddress.getByName` untuk hostname/IPv6. Pastikan `MainActivity.UDP_SILENCE_FALLBACK_NS` naik ke `6_000_000_000L` (6 dtk) saat mode Remote agar tidak salah fallback ke TCP karena jitter awal antar negara. |

---

## 3. Keamanan & Privasi (Defense-in-Depth)

1. **Wajib lewat tunnel E2EE saat di internet:** RevDesk **tidak** menambahkan TLS/DTLS kustom di dalam v1; keamanan transport jarak jauh **sepenuhnya bergantung** pada ZeroTier atau WireGuard.
2. **Peringatan alamat non-privat:** jika pengguna memasukkan IP publik (di luar `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, `127.0.0.0/8`, `fc00::/7`, `fe80::/10`), UI menampilkan peringatan kuning bahwa trafik RevDesk **tidak terenkripsi** dan menyarankan memakai ZeroTier/WireGuard.
3. **Passphrase / Secret opsional untuk Remote:**
   - Di LAN: tetap default PIN 6 digit acak (mudah diketik).
   - Di Remote: pengguna dapat mengatur secret panjang (≥ 12 karakter) agar meski ada salah konfigurasi overlay, tebakan offline pada handshake HMAC-SHA256 menjadi tidak praktis.
   - CLI mendukung environment variable `REVDESK_SECRET` (prioritas di bawah `--secret`, agar rahasia tidak terekspos di daftar proses).
   - Secret dan PIN **tidak pernah** ditulis ke disk, `SharedPreferences`, maupun log.
4. **Rate limiting ketat di mode Remote:** 3 kegagalan dalam 60 detik memblokir IP tersebut selama 120 detik (menurunkan risiko brute-force tanpa mengganggu penggunaan sah).
5. **Risiko ZeroTier v1.12.x di API 25:** didokumentasikan eksplisit di `README.md`. Untuk pemakaian sensitif jangka panjang, dokumentasikan alternatif **WireGuard resmi** (didukung penuh API 24+).
6. **Input & Audio tetap dapat dimatikan:** pengguna dapat memakai `--no-input` di host dan membiarkan audio mati (default) saat mengakses dari jaringan luar.

---

## 4. Perilaku Runtime & Penanganan Edge Case

1. **Beda subnet lokal (mDNS tidak menemukan Mac):**
   - Pengguna cukup mengisi IP LAN Mac (atau memilih dari **Host Tersimpan**), lalu menyambung seperti biasa.
   - Jika firewall router memblokir UDP lintas subnet, tablet otomatis fallback ke TCP setelah 3 detik (LAN) atau 6 detik (Remote).
2. **Input IPv6 / Hostname:**
   - `hostInput` menerima IPv4 (`10.147.17.5`), IPv6 (`fd00::1` atau `[fd00::1]`), maupun hostname (`macbook.local` atau domain DDNS).
   - `ControlClient` dan `SavedHostsStore` menormalisasi tanda kurung siku `[...]` pada IPv6 sebelum membuka `InetSocketAddress`.
3. **Bandwidth & Jitter Antar Negara:**
   - Mode **Remote** default: `30 fps`, `1000 kbps`, `TCP` (opsional `UDP` bila jalur P2P langsung stabil), `audio` mati.
   - Di `ScreenCaptureService` / `VideoEncoder`: saat `fps == 15`, `minimumFrameInterval = 1/15` s dan `flushTick` tetap mendorong frame terakhir keluar dari decoder SM-T285.
   - Saat koneksi terputus sementara akibat perpindahan BTS/Wi-Fi, `ControlClient` melakukan reconnect dengan backoff `1 → 2 → 4 → 8 detik`.
   - `maxTcpInflightBytes = 192 KB` pada mode Remote mencegah *thrashing* keyframe saat RTT 150–250 ms (`1 Mbps × 0,25 s ≈ 31 KB`, sehingga keyframe 60–100 KB masih muat bersama beberapa P-frame tanpa terus-menerus di-drop).
4. **Kompatibilitas Mundur (v1):**
   - Tidak ada perubahan byte pada framing TCP/UDP maupun pesan `HELLO` / `AUTH_OK`.
   - Host lama tetap bisa menerima `30/60 fps` & `1000–6000 kbps`; jika client baru meminta `15 fps` atau `500 kbps` ke host lama, host lama tetap menjawab sesuai fallback existing di `ControlServer.negotiate` (`defaultFps` / `defaultBitrateKbps`).

---

## 5. Rencana Pengujian & Verifikasi

1. **Unit test Swift (`mac-host/Tests/RevDeskCoreTests/`):**
   - `NetworkInfo` / `AddressClassifier`: klasifikasi IP LAN vs VPN/overlay (`utun*`, `zt*`, `100.64.0.0/10`, `fc00::/7`) vs IP publik.
   - `PairingCrypto.isValidSecret`: menerima PIN 6 digit & passphrase 12–128 byte, menolak string pendek/kosong/> 128 byte/non-printable control chars.
   - `UpdateParamsPayload.validated()`: menerima `15 fps` & `500 kbps`, menolak `10 fps` / `499 kbps` / `6001 kbps`.
   - `CLIOptions.parse`: flag `--remote`, `--secret`, env `REVDESK_SECRET`.
2. **Unit test Java (`android-app/test.sh`):**
   - `SavedHostsStore` / parser serialization murni (tambah, update duplikat IP+port, hapus, batas 10 entri, normalisasi IPv6 `[...]`, **memastikan PIN/secret tidak pernah tersimpan**).
   - `ProtocolTest`: `isValidSecret`, `isPrivateOrOverlayAddress` (RFC1918, CGNAT `100.64.x`, ZeroTier/private, IPv6 ULA/link-local, IP publik), dan `UpdateParams` `15 fps` / `500 kbps`.
   - `ClientLoopbackTest`: autentikasi dengan passphrase panjang (> 6 karakter), timeout mode Remote, dan reconnect backoff.
3. **Uji Lapangan (Wajib Sebelum Dipakai Rutin):**
   - **Beda jaringan nyata via hotspot HP:** MacBook di Wi-Fi rumah, SM-T285 di hotspot 4G/5G HP (lepas dari Wi-Fi rumah), keduanya terhubung ke ZeroTier network yang sama.
   - Verifikasi `RevDesk.app` menampilkan IP ZeroTier, SM-T285 tersambung dari **Host Tersimpan** memakai secret panjang, gambar jalan lancar di `15/30 fps` + `500–1000 kbps`, kontrol sentuh berfungsi, dan reconnect pulih saat Wi-Fi tablet dimatikan-nyalakan.
   - Verifikasi IP publik polos memicu peringatan keamanan kuning di UI tablet.
   - Verifikasi mode LAN lama (mDNS + PIN 6 digit) tetap jalan normal tanpa regresi.

---

## 6. Di Luar Scope (YAGNI)
- Tidak membangun server relay/TURN milik sendiri atau integrasi akun cloud.
- Tidak menanam enkripsi TLS/DTLS kustom di dalam binary RevDesk (sudah ditangani ZeroTier/WireGuard).
- Tidak memaketkan APK ZeroTier/WireGuard ke dalam repo.
