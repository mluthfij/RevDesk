# Desain Sistem: Mode Cloudflare Tunnel (`WSS :443`) RevDesk

Tanggal: 2026-12-24
Status: Diimplementasikan (2026-12-24), menunggu instalasi `cloudflared` dan uji lapangan di `STARBUCKS WIFI`
Relasi: Melengkapi [2026-12-23-sm-t285-second-monitor-design.md](2026-12-23-sm-t285-second-monitor-design.md), [2026-12-24-audio-streaming-design.md](2026-12-24-audio-streaming-design.md), dan [2026-12-24-remote-cross-network-design.md](2026-12-24-remote-cross-network-design.md)
Target Perangkat:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1.2, API 25, `armeabi-v7a`, RAM 1.5 GB)

---

## 1. Tujuan, Konteks & Keputusan yang Disetujui

Memungkinkan **RevDesk** berjalan di **Wi-Fi publik/ketat mana pun yang memblokir VPN & UDP** (terbukti di lapangan pada `STARBUCKS WIFI`, di mana UDP `9993`, ICMP `ping`, dan koneksi langsung ke IP root server ZeroTier `84.17.53.155` diblokir, sementara **TCP `443` ke domain Cloudflare** lolos dan SM-T285 memiliki TLS 1.2 serta root CA modern seperti `ISRG Root X1` / GlobalSign / DigiCert / GTS).

**Keputusan yang disetujui:**
- **Transport tambahan `wss://` di TCP port `443`** memakai **Cloudflare Tunnel (`cloudflared`)** — gratis, nol VPS, dan **tablet SM-T285 tidak memerlukan aplikasi VPN apa pun**.
- **Mendukung dua mode tunnel Cloudflare** melalui satu listener lokal yang sama:
  1. **Quick Tunnel (`trycloudflare.com`)** — tanpa domain/akun Cloudflare; URL berubah setiap start.
  2. **Named Tunnel (domain sendiri)** — URL tetap (`wss://revdesk.domainanda.com`) untuk disimpan di *Host Tersimpan* tablet.
- **`cloudflared` dikelola otomatis oleh `RevDesk.app` dan CLI** (bila binary terpasang di Mac), termasuk menangkap URL Quick Tunnel dan menghentikan child process saat host berhenti. User juga tetap dapat menjalankan `cloudflared` secara manual dengan `--tunnel-url`.
- **Pendekatan A:** listener WebSocket kedua khusus di **`127.0.0.1:<wsPort>`** memakai `NWProtocolWebSocket` bawaan macOS `Network.framework`, dan `WebSocketStream.java` murni Java (RFC 6455 minimal) di Android. **Nol dependensi pihak ketiga baru** di Swift maupun Java; APK tetap ringan dan `build.sh` tetap tanpa Gradle.
- **Mode LAN (`TCP 47910` + `UDP`) dan mode ZeroTier tidak diubah** dan tetap menjadi jalur utama berlatensi terendah di jaringan yang mengizinkannya.

---

## 2. Arsitektur & Komponen

```text
LAN / ZeroTier (tidak berubah)
  SM-T285 ◄── TCP 47910 + UDP (video/audio) ──► ControlServer (0.0.0.0:47910)

Mode Tunnel WSS (Wi-Fi ketat / tanpa VPN di tablet)
  SM-T285 ◄── wss://... (TCP 443, binary TM frames) ──► Cloudflare Edge
                                                            │
                                          (outbound HTTPS/QUIC dari Mac)
                                                            ▼
                                               cloudflared (dikelola RevDesk)
                                                            │
                                        ws://127.0.0.1:47911 (loopback saja)
                                                            ▼
                                        ControlServer WS listener (NWProtocolWebSocket)
                                                            │
                                       (1 mesin protokol TM; TCP frame only, tanpa UDP)
```

### Rincian Komponen `mac-host`

| Komponen | Lokasi | Tanggung Jawab |
|---|---|---|
| `TunnelConfig` | `mac-host/Sources/RevDeskCore/TunnelConfig.swift` (baru) | Pure Swift: parsing & validasi URL endpoint (`wss://` untuk internet; `ws://` hanya untuk loopback `127.0.0.1`/`::1`/`localhost`), `parseQuickTunnelUrl(from:)` (konversi `https://*.trycloudflare.com` → `wss://*.trycloudflare.com`), `generateTunnelPassphrase()` (16 karakter alfanumerik aman via `SecRandomCopyBytes`), serta `isValidTunnelSecret(_:)` (menolak PIN 6 digit, mewajibkan 12–128 karakter tanpa karakter kontrol). |
| `ControlServer` | `mac-host/Sources/RevDeskHostLib/ControlServer.swift` | Tambah parameter opsional `tunnelPort: UInt16?`. Jika diset, membuka listener `NWListener` kedua menggunakan `NWParameters` dengan `NWProtocolWebSocket.Options` (`autoReplyPing = true`, `maximumMessageSize = 2 * 1_024 * 1_024`, `setClientRequestHandler` untuk membaca header `CF-Connecting-IP` hanya sebagai kunci rate limiter/log) dan `requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwWsPort)` tanpa Bonjour. Abstraksi tipis `ClientConnection` memisahkan `receive(minimumIncompleteLength:)` (TCP) dan `receiveMessage` (WS binary opcode), serta `send` (raw TCP vs `NWProtocolWebSocket.Metadata(opcode: .binary)`). Menolak frame `.text` non-binary. Koneksi yang masuk lewat listener WS **selalu** diperlakukan dengan `RemotePolicy.forMode(remote: true)` dan memaksa `transport = .tcp` (tanpa UDP). |
| `CloudflareTunnelManager` | `mac-host/Sources/RevDeskHostLib/CloudflareTunnelManager.swift` (baru) | Mencari `cloudflared` di `PATH`, `/opt/homebrew/bin/cloudflared`, dan `/usr/local/bin/cloudflared`. Mendukung mode `.quick(localPort:)` (`cloudflared tunnel --no-autoupdate --url http://127.0.0.1:<wsPort>`), `.namedToken(tokenEnvValue:)` (mengirim lewat env `TUNNEL_TOKEN` ke child process dengan `cloudflared tunnel --no-autoupdate run`), dan `.namedConfig(name:)` (`cloudflared tunnel --no-autoupdate run <name>`). Membaca stdout/stderr secara async, mendeteksi URL Quick Tunnel (timeout 20 detik), dan menghentikan child process dengan bersih (`SIGTERM`, lalu `SIGKILL` bila masih hidup setelah 2 detik). |
| `HostSession` | `mac-host/Sources/RevDeskHostLib/HostSession.swift` | Tambah `tunnelMode`, `tunnelPort` (default `port + 1` = `47911`), `tunnelUrl`, dan `tunnelStatus` di `HostConfiguration` / `HostStatus`. Saat `tunnelMode != .off`, aktifkan listener WS loopback, paksa `remoteMode = true` untuk policy sesi tunnel, jalankan `CloudflareTunnelManager`, dan matikan tunnel saat `shutdown`. |
| `CLI` (`revdesk-host`) | `mac-host/Sources/RevDeskHost/main.swift` | Tambah opsi: `--tunnel` (Quick Tunnel), `--tunnel-name NAMA` (Named Tunnel lokal `~/.cloudflared/config.yml`), `--tunnel-token-env` (Named Tunnel via env `CLOUDFLARED_TUNNEL_TOKEN`), `--tunnel-port N` (default `port + 1`), `--tunnel-url wss://...` (tampilan banner bila `cloudflared` dijalankan manual). Bila tunnel aktif dan tidak ada `--secret` / `REVDESK_SECRET`, otomatis buat passphrase 16 karakter dan tampilkan di banner. Menolak `--pin` 6 digit jika mode tunnel aktif. |
| `RevDeskApp` | `mac-host/Sources/RevDeskApp/{HostController,PopoverViewController}.swift` | Tambah switch **Cloudflare Tunnel (WSS :443)** (aktif/mati saat host berhenti, seperti *Mode Remote*), baris **WSS** di kartu koneksi aktif dengan tombol **Salin URL**, dan tampilan status tunnel (`Memulai…`, URL `wss://…`, atau error bila `cloudflared` belum terpasang). Saat tunnel aktif tanpa custom passphrase ≥ 12 karakter, `HostController` otomatis membuat passphrase 16 karakter di memori (berlaku bersama untuk listener WS dan LAN selama tunnel aktif). Untuk Named Tunnel via token, `HostController` membaca env `CLOUDFLARED_TUNNEL_TOKEN` bila tersedia (tanpa menyimpan token ke `UserDefaults`). |

### Rincian Komponen `android-app`

| Komponen | Lokasi | Tanggung Jawab |
|---|---|---|
| `Protocol.java` | `android-app/src/main/java/com/revdesk/client/Protocol.java` | Tambah `Endpoint` + `parseEndpoint(raw, defaultPort)` yang membedakan alamat LAN/VPN (`host`, `port`, `useWebSocket = false`) vs URL WebSocket (`wss://host[:port][/path]`, default port `443`, `useWebSocket = true`, `secure = true`; `ws://` hanya diterima bila host loopback `127.0.0.1`, `::1`, atau `localhost`). Tambah `isValidTunnelSecret(secret)` (menolak PIN 6 digit, wajib 12–128 karakter tanpa karakter kontrol). |
| `WebSocketStream.java` | `android-app/src/main/java/com/revdesk/client/WebSocketStream.java` (baru) | Pure Java (tanpa `android.*` dan tanpa `java.util.Base64` karena API 25 belum punya `java.util.Base64`; gunakan encoder Base64 RFC 4648 mini ~20 baris agar jalan di JVM 8 maupun Android API 23–25). Membuka `SSLSocket` (TLS 1.2+ dengan verifikasi hostname eksplisit: `SSLParameters.setEndpointIdentificationAlgorithm("HTTPS")` pada API 24+, fallback `HttpsURLConnection.getDefaultHostnameVerifier()` pada API 23) atau `Socket` biasa *khusus* loopback. Melakukan HTTP/1.1 Upgrade RFC 6455, memvalidasi `101 Switching Protocols` + `Sec-WebSocket-Accept` (SHA-1 + Base64). Menyediakan `InputStream` (reassemble frame binary + continuation, batas pesan 2 MB, auto-balas `Ping`→`Pong`, menangani `Close`, menolak frame `text`) dan `OutputStream` (mengirim binary frame ter-mask dengan kunci acak `SecureRandom`, thread-safe lewat `writeLock`). |
| `ControlClient.java` | `android-app/src/main/java/com/revdesk/client/ControlClient.java` | Tambah overload `connect(Endpoint, ...)` (overload lama tetap utuh untuk kompatibilitas). Saat `endpoint.useWebSocket`: buka `WebSocketStream`, paksa `preferTcp = true`, `udpPort = 0`, `remoteMode = true`, validasi secret via `Protocol.isValidTunnelSecret`, dan jalankan `ControlFrameReader` + writer di atas stream WebSocket yang sama. |
| `SavedHostsStore.java` | `android-app/src/main/java/com/revdesk/client/SavedHostsStore.java` | Dukung penyimpanan URL `wss://...` di field `host` (port `443`, `remotePreset = true`), tetap **tanpa** menyimpan passphrase/PIN. |
| `MainActivity.java`, `activity_main.xml`, `strings.xml` | `android-app/` | Kolom alamat menerima `wss://...` langsung (hint diperbarui). Jika teks diawali `wss://` (atau `ws://` loopback), otomatis: centang **Mode Remote**, pilih **TCP** & nonaktifkan radio UDP sementara, default `30 fps` / `1 Mbps` / audio mati, sembunyikan peringatan IP publik polos (karena sudah terenkripsi TLS), isi port otomatis `443`, dan ubah field PIN menjadi input **Passphrase** (`textVisiblePassword` / `textPassword` ≥ 12 karakter). |

---

## 3. Keamanan & Privasi

1. **Loopback-only di Mac:** listener WebSocket hanya mengikat `127.0.0.1:<wsPort>` dan tidak didaftarkan ke Bonjour — hanya `cloudflared` lokal yang dapat menjangkaunya.
2. **Passphrase wajib ≥ 12 karakter di jalur tunnel:** PIN 6 digit **ditolak** pada mode tunnel baik di Mac maupun Android. Jika user tidak menyetel `--secret` / `REVDESK_SECRET`, Mac membuat passphrase 16 karakter acak di memori (tidak pernah ditulis ke disk atau log).
3. **Kerahasiaan token Named Tunnel:** `CLOUDFLARED_TUNNEL_TOKEN` dikirim ke proses `cloudflared` melalui environment variable `TUNNEL_TOKEN`, **bukan** lewat argumen baris perintah (agar tidak terbaca lewat `ps`) dan **tidak** disimpan ke `UserDefaults` maupun log.
4. **Penanganan `CF-Connecting-IP`:** header hanya dibaca di listener loopback WS untuk memisahkan bucket `AuthRateLimiter` per IP klien asli dan untuk teks log (bila kosong, fallback ke `"tunnel"`). Header ini **tidak pernah** digunakan untuk melewati autentikasi.
5. **Anti-hijack & brute force:** rate limiter mode Remote membatasi `3` kegagalan dalam `60` detik → blokir `120` detik. Koneksi tunnel baru yang masuk ketika sudah ada sesi aktif **tetap wajib** lolos passphrase HMAC-SHA256 sebelum menggantikan sesi aktif.
6. **Tolak `ws://` ke internet:** Android menolak URL `ws://` selain loopback (`127.0.0.1`, `::1`, `localhost`). TLS di `wss://` selalu memverifikasi sertifikat sistem dan hostname (tidak pernah memasang `TrustAllManager`).
7. **Fair use & kepatuhan jaringan:** rekomendasi default `15–30 fps` / `0,5–1 Mbps` menjaga pemakaian bandwidth Cloudflare tetap ringan untuk kerja/dokumen; pengguna tetap diingatkan untuk mematuhi kebijakan Wi-Fi yang dipakai.

---

## 4. Perilaku Runtime & Penanganan Error

- **`cloudflared` belum terpasang:** saat mode tunnel dinyalakan, `RevDesk` langsung gagal dengan pesan jelas (tanpa crash) yang menyarankan `brew install cloudflared`. Host LAN tetap dapat dipakai bila switch tunnel dimatikan.
- **Quick Tunnel gagal start / URL tidak muncul (20 detik):** child process dimatikan, error ditampilkan di log CLI / kartu error `RevDesk.app`.
- **Keepalive Cloudflare:** Cloudflare menutup WebSocket idle setelah `100` detik; RevDesk sudah mengirim `PING` tiap `2` detik (mode Remote), jauh di bawah batas tersebut.
- **Ukuran pesan & frame non-binary:** kedua sisi membatasi satu pesan binary WebSocket maks. `2 MB` (di atas `MAX_TCP_VIDEO_PAYLOAD` = ~1,2 MB). Frame `text` ditolak segera agar parser `TM` tidak membuffer data sampah.
- **Koneksi putus sementara di Wi-Fi publik:** `ControlClient` melakukan reconnect otomatis dengan backoff `1 → 2 → 4 → 8` detik.
- **TCP-only di tunnel:** `ControlServer` selalu menjawab `transport = .tcp` pada sesi WebSocket; audio (bila diaktifkan manual oleh user) ikut dikirim via `MSG_TCP_AUDIO_FRAME`.
- **Shutdown bersih:** `SIGTERM` dikirim ke `cloudflared` saat host berhenti atau aplikasi keluar, dengan fallback `SIGKILL` setelah 2 detik agar tidak ada proses yatim.

---

## 5. Rencana Pengujian & Verifikasi

1. **Unit test Swift (`mac-host/Tests/RevDeskCoreTests/`):**
   - `TunnelConfigTests`: `parseQuickTunnelUrl`, `validateTunnelUrl` (`wss://` lolos, `ws://` publik ditolak, `ws://127.0.0.1` lolos), `isValidTunnelSecret` (PIN 6 digit ditolak, passphrase 12–128 lolos, > 128 & control char ditolak), `generateTunnelPassphrase` (panjang & karakter valid).
   - Smoke test CLI `revdesk-host`: penolakan `--pin 123456` saat `--tunnel` aktif, dan penolakan saat `--tunnel-name` + `--tunnel-token-env` dipakai bersamaan.
2. **Unit test Java (`android-app/test.sh`):**
   - `WebSocketStreamTest`: handshake RFC 6455 (termasuk validasi `Sec-WebSocket-Accept`), encode/decode frame binary kecil/sedang (126-bit & 64-bit length), fragmentation/continuation, auto-pong saat menerima `Ping`, penolakan `ws://` non-loopback, penolakan frame `text`, penolakan pesan > 2 MB.
   - `ProtocolAndReassemblerTest`: `parseEndpoint` (IPv4, IPv6 `[...]`, hostname, `wss://host`, `wss://host:8443/path`, penolakan `ws://example.com` dan skema `http://`), `isValidTunnelSecret`.
   - `SavedHostsTest`: simpan/baca/hapus URL `wss://revdesk.example.com`.
   - `ClientLoopbackTest`: sesi lengkap `ControlClient` (HELLO → CHALLENGE → AUTH_PROOF passphrase → AUTH_OK → VIDEO_CONFIG → TCP_VIDEO_FRAME → PING/PONG → INPUT → DISCONNECT) melalui loopback WebSocket server mini di test.
3. **Build & Uji Lapangan Nyata:**
   - `swift test`, `swift build -c release`, build & sign `mac-host/build/RevDesk.app`, `bash android-app/test.sh`, dan build + install `RevDesk-SM-T285.apk`.
   - Uji langsung dengan **Mac di hotspot** dan **SM-T285 di `STARBUCKS WIFI` (tanpa ZeroTier)**: nyalakan Quick Tunnel di Mac, sambungkan SM-T285 ke `wss://*.trycloudflare.com` dengan passphrase ≥ 12 karakter, cek stream `15/30 fps` + `0,5–1 Mbps`, sentuhan, audio opsional, reconnect, serta pastikan mode LAN (`47910` + UDP) tidak mengalami regresi.

---

## 6. Di Luar Scope (YAGNI)

- Tidak menambahkan scanner QR / kamera di SM-T285 (cukup tombol Salin URL di `RevDesk.app` dan paste/ketik di *Host Tersimpan*).
- Tidak menambahkan login/OAuth Cloudflare Access ke dalam APK SM-T285 (autentikasi cukup lewat passphrase kuat RevDesk).
- Tidak memaketkan binary `cloudflared` ke dalam bundle `.app` atau repo (cukup deteksi hasil `brew install cloudflared`).
- Tidak mengubah format wire `TM` maupun menghapus dukungan LAN / ZeroTier.
