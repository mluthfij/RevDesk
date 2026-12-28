# Desain Sistem: SM-T285 Wireless Second Monitor (macOS → Android)

Tanggal: 2026-12-23
Status: Diimplementasikan (2026-12-24). Penyimpangan dari desain di bawah tercatat di §9; bila bertentangan, §9 yang berlaku.
Target Perangkat:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1, API 25), RAM 1.5 GB, layar **1280×800 (16:10)**, Wi-Fi **2.4 GHz saja (`802.11 b/g/n`)**

---

## 1. Tujuan & Batasan Utama

Menjadikan SM-T285 sebagai **Extended Display** nirkabel (Wi-Fi LAN saja, tanpa kabel saat pemakaian harian) untuk MacBook Pro M1 Pro dengan latensi serendah mungkin yang realistis dicapai di atas Wi-Fi 2.4 GHz.

**Batasan & Realita Teknis:**
- **Target latensi:** **~25–60 ms** *motion-to-photon* pada jaringan 2.4 GHz bersih (latensi 0 ms murni secara fisika mustahil di Wi-Fi, sehingga desain difokuskan untuk menghilangkan seluruh *buffering*, *reordering*, *power-save*, dan konversi warna yang bisa dihindari).
- **MVP Display-Only:** Belum mencakup input sentuh (*touch* → klik mouse macOS) agar komponen tetap minimal dan tidak memerlukan izin *Accessibility* di macOS. Tipe pesan kontrol tetap menyediakan ruang ekspansi di masa depan tanpa merombak protokol. *(Kontrol sentuh ditambahkan kemudian tanpa memutus kompatibilitas: lihat §10.)*
- **Lingkungan Jaringan:** Khusus **Wi-Fi LAN pribadi/tepercaya** (bukan Wi-Fi publik).
- **Build Toolchain Terverifikasi di Mesin Host:**
  - `swiftc`: Apple Swift 6.4.4 (`arm64-apple-macosx27.2.0`)
  - Android SDK: `~/Library/Android/sdk` (`platforms/android-35`, `build-tools/34.0.0`, `platform-tools/adb`)
  - Android Studio JBR: OpenJDK 25.0.4.1; cache Gradle lokal yang ada: `gradle-8.10.2-bin`. Saat implementasi Android build, dipilih salah satu jalur yang terverifikasi kompatibel (JDK 17/21 dengan Gradle/AGP, atau toolchain CLI SDK `aapt2`/`javac`/`d8`/`zipalign`/`apksigner` langsung dengan OpenJDK 25 — diputuskan eksplisit saat menyusun *implementation plan*).
- **Android API Target:** `minSdk = 23` (tetap kompatibel dengan Android 6.0+ termasuk LineageOS 14.1 API 25 dan mengaktifkan `KEY_OPERATING_RATE`), `compileSdk = 35`, `targetSdk = 35`.
- **Ketergantungan:** Nol *third-party library* berat di Mac maupun APK agar hemat RAM 1.5 GB dan waktu *startup* cepat.

---

## 2. Arsitektur Tingkat Tinggi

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
│  UdpVideoSender (MTU ≤ 1200 B, DSCP EF) ────┼──── Video H.264 (UDP) ──────────►│   • Zero jitter buffer, drop frame lama    │
│  (Opsi fallback: TCP video stream)          │                                  │           │                                │
│                                             │                                  │  MediaCodec HW H.264 (KEY_OPERATING_RATE)  │
│  Bonjour Advertiser (_revdesk._tcp.)         │                                  │           │ (zero-copy)                    │
│  ControlServer (TCP, TCP_NODELAY)           │                                  │  SurfaceView (fullscreen immersive sticky) │
└─────────────────────────────────────────────┘                                  └────────────────────────────────────────────┘
```

### Struktur Direktori Target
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
└── android-app/                      # Aplikasi Android ringan (Java, Views murni)
    ├── AndroidManifest.xml
    ├── res/                          # Layout minimal + overlay HUD + tema fullscreen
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

## 3. Spesifikasi Protokol Biner (v1)

Semua integer multi-byte menggunakan **big-endian (network byte order)**.

### 3.1 Discovery
- Mac mempublikasikan layanan Bonjour/mDNS:
  - Service type: `_revdesk._tcp.`
  - Port: TCP Control Port (default `47910`, dapat diubah via CLI `--port`).
  - TXT record: `v=1`, `w=1280`, `h=800`, `name=<hostname>` (tanpa PIN dan tanpa data sensitif).
- Android menggunakan `NsdManager` untuk auto-discovery, disertai input manual `IP:Port` sebagai fallback jika router mengaktifkan multicast filtering / AP isolation.

### 3.2 TCP Control Channel (`TCP_NODELAY = true`)
Format frame TCP:
```text
[magic: 2B = 0x54 0x4D ("TM")] [version: 1B = 0x01] [msgType: 1B] [length: 4B uint32] [payload: length B]
```
Batas ukuran maksimum `length`: `65536` byte (menolak frame lebih besar untuk mencegah alokasi memori tak terkendali).

Daftar `msgType`:
| Kode | Nama | Arah | Payload |
|---|---|---|---|
| `0x01` | `HELLO` | Client → Host | `udpPort: uint16`, `reqWidth: uint16`, `reqHeight: uint16`, `reqFps: uint8`, `reqBitrateKbps: uint16`, `transportPref: uint8` (`0=UDP`, `1=TCP`) |
| `0x02` | `CHALLENGE` | Host → Client | `nonce: 32B` (CSPRNG per koneksi) |
| `0x03` | `AUTH_PROOF` | Client → Host | `hmac: 32B` (`HMAC-SHA256(key=UTF8(pin6digit), msg=nonce || "revdesk-v1")`) |
| `0x04` | `AUTH_OK` | Host → Client | `sessionId: uint64`, `actualWidth: uint16`, `actualHeight: uint16`, `actualFps: uint8`, `transportMode: uint8` (`0=UDP`, `1=TCP`) |
| `0x05` | `AUTH_FAIL` | Host → Client | `reasonCode: uint8` (`1=BAD_PIN`, `2=BAD_VERSION`, `3=BUSY`), lalu koneksi ditutup |
| `0x06` | `VIDEO_CONFIG` | Host → Client | `spsLen: uint16`, `sps: B[]`, `ppsLen: uint16`, `pps: B[]` (Annex-B atau raw NAL tanpa start code; dipilih **raw NAL tanpa start code**, Android menambahkan `00 00 00 01` saat memfeed ke `MediaCodec` agar konsisten) |
| `0x07` | `REQUEST_IDR` | Client → Host | `lastGoodSeq: uint32` |
| `0x08` | `UPDATE_PARAMS` | Client → Host | `reqFps: uint8`, `reqBitrateKbps: uint16` (validasi server: fps ∈ {30, 60}, bitrate ∈ [1000, 6000] kbps) |
| `0x09` | `PING` | Dua arah | `timestampMs: uint64` |
| `0x0A` | `PONG` | Dua arah | `timestampMs: uint64` (untuk estimasi RTT di HUD) |
| `0x0B` | `TCP_VIDEO_FRAME` | Host → Client | Hanya jika `transportMode = TCP`: `frameSeq: uint32`, `flags: uint8` (`bit0=KEYFRAME`), `ptsUs: uint64`, `nalData: B[]` |
| `0x0C` | `DISCONNECT` | Dua arah | Kosong (penutupan bersih) |
| `0x0D` | `INPUT_POINTER` | Client → Host | `action: uint8` (`0=move`, `1=down`, `2=up`), `button: uint8` (`0=kiri`, `1=kanan`), `x: uint16`, `y: uint16` (0–65535 selebar/setinggi layar) — §10 |
| `0x0E` | `INPUT_SCROLL` | Client → Host | `phase: uint8` (`1=began`, `2=changed`, `3=ended`, `4=momentumBegan`, `5=momentum`, `6=momentumEnded`), `dx: int16`, `dy: int16` (gerak jari dalam 1/65535 lebar/tinggi, positif = kanan/bawah), `x: uint16`, `y: uint16` — §10 |
| `0x0F` | `INPUT_STATUS` | Host → Client | `inputState: uint8` (`0=unavailable`, `1=needsPermission`, `2=active`, `3=dryRun`), hanya ke client yang meminta sentuh — §10 |
| `0x10` | `INPUT_SWIPE` | Client → Host | `fingers: uint8` (`3`), `direction: uint8` (`1=up`, `2=down`, `3=left`, `4=right`), `x: uint16`, `y: uint16` (0–65535 selebar/setinggi layar) — §10 |
| `0x11` | `INPUT_MOVE_REL` | Client → Host | `dx: int16`, `dy: int16` (gerak kursor relatif dalam 1/65535 lebar/tinggi layar, mode Trackpad) — §10 |
| `0x12` | `INPUT_TEXT` | Client → Host | `flags: uint8` (`bit0=submitEnter`), `len: uint16` (≤ 4096), `utf8: B[]` (teks staged dari keyboard virtual tablet) — §10 |
| `0x13` | `INPUT_KEY` | Client → Host | `keyCode: uint8` (`1=Return`, `2=Backspace`, `3=Tab`, `4=Escape`) — §10 |
| `0x14` | `SHOW_KEYBOARD` | Host → Client | Kosong; dikirim saat klik kiri dari tablet memfokuskan kolom input teks yang bisa diedit — §10 |

Tambahan opsional (§10): `HELLO` boleh membawa byte ke-11 `capabilities` (`bit0 = touch input`), dan `AUTH_OK` boleh membawa byte ke-15 `inputState`. Kedua sisi mengabaikan byte di luar yang mereka kenal, dan menganggap byte yang tidak ada bernilai 0.

### 3.3 UDP Video Datagram (Jalur Utama)
Ukuran total payload UDP maksimum: **1200 byte** (mencegah IP fragmentation di MTU 1500 Wi-Fi 2.4 GHz).

Header tetap: **28 byte**
```text
Offset  Size  Field
0       2     magic       (0x54 0x56 = "TV")
2       1     version     (0x01)
3       1     flags       (bit0 = KEYFRAME, bit1 = END_OF_FRAME)
4       8     sessionId   (uint64 — cocokkan dengan AUTH_OK; drop jika tidak cocok)
12      4     frameSeq    (uint32 — naik +1 setiap video frame)
16      2     fragIdx     (uint16 — indeks fragment 0..fragCount-1)
18      2     fragCount   (uint16 — total fragment untuk frame ini)
20      8     ptsUs       (uint64 — timestamp capture dalam mikrodetik)
28      N     payload     (maks 1172 byte, potongan raw Annex-B frame: 00 00 00 01 + NAL)
```
Format payload frame utuh sebelum dipecah: H.264 **Annex-B** (`00 00 00 01` + NAL unit). Pada setiap *keyframe* (IDR), Host menyertakan SPS dan PPS tepat sebelum IDR NAL sehingga decoder bisa pulih seketika tanpa menunggu pesan TCP.

**Aturan Drop & Zero-Jitter-Buffer (Client):**
- Jika `frameSeq < lastSubmittedSeq`, buang datagram (frame basi).
- Jika `frameSeq > currentAssemblySeq` sementara frame sebelumnya belum lengkap:
  - Buang frame sebelumnya (jangan menunggu paket telat).
  - Catat *sequence gap* dan kirim `REQUEST_IDR` via TCP (throttle minimal **150 ms**).
  - Mulai merakit frame baru hanya jika ia merupakan `KEYFRAME`, atau simpan sementara dalam mode *awaitingKeyframe = false* sampai error terdeteksi (strategi: setelah terjadi gap frame, aktifkan flag `awaitingKeyframe = true` sampai menerima `KEYFRAME` utuh supaya tidak muncul artefak rusak/macroblock di layar).
- Frame utuh yang selesai dirakit langsung diserahkan ke `MediaCodec` tanpa antrean *jitter buffer*.

---

## 4. Pipeline Ultra-Low Latency

### 4.1 MacBook Pro M1 Pro (`mac-host/`)
- **Virtual Display:** `CGVirtualDisplayDescriptor` & `CGVirtualDisplaySettings` (runtime Objective-C dinamis, dengan fallback pesan error jelas bila class/selector berubah di versi macOS mendatang). Mode tunggal non-HiDPI **1280×800 @ 60 Hz** (tajam 1:1 di panel fisik SM-T285 dan memangkas piksel 4× dibanding HiDPI).
- **Capture (`ScreenCaptureKit`):**
  - `SCStreamConfiguration.width = 1280`, `height = 800`
  - `pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (NV12 native encoder)
  - `queueDepth = 1`
  - `showsCursor = true`
  - `minimumFrameInterval = CMTime(value: 1, timescale: targetFps)` (`60` atau `30`)
  - `CMSampleBuffer.imageBuffer` dikirim langsung ke `VTCompressionSessionEncodeFrame` (*zero-copy* `IOSurface`).
- **Encoder (`VideoToolbox`):**
  - Codec: `kCMVideoCodecType_H264`
  - `kVTCompressionPropertyKey_RealTime = true`
  - `kVTCompressionPropertyKey_AllowFrameReordering = false` (0 B-frames)
  - `kVTCompressionPropertyKey_MaxFrameDelayCount = 0`
  - `kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality = true`
  - `kVTCompressionPropertyKey_ProfileLevel = kVTProfileLevel_H264_Baseline_AutoLevel`
  - `kVTCompressionPropertyKey_AverageBitRate`: default **2.500.000 bps** (preset: 1.5 / 2.5 / 4.0 Mbps; rentang aman 1.0–6.0 Mbps)
  - `kVTCompressionPropertyKey_DataRateLimits`: `[bytesPerSec * 1.25, 1.0]` untuk menahan *bitrate burst* pemicu *bufferbloat* Wi-Fi 2.4 GHz
  - `kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration = 2.0` (backup keyframe periodik 2 detik bila jaringan tidak stabil, selain IDR on-demand)
  - `kVTEncodeFrameOptionKey_ForceKeyFrame` pada frame pertama setelah auth dan setiap `REQUEST_IDR` (di-throttle min 150 ms).
- **UDP Socket:** `IP_TOS = 0xB8` (DSCP EF — Express Forwarding) dan `SO_SNDBUF = 131072` (128 KB, tidak menumpuk frame lama).
- **Grace Period:** Ketika client disconnect, `CGVirtualDisplay` ditahan **15 detik** (configurable `--grace-seconds`) sebelum dilepas agar posisi jendela Mac tidak berpindah-pindah saat Wi-Fi berkedip sebentar.

### 4.2 SM-T285 (`android-app/`)
- **Display:** `SurfaceView` fullscreen dengan mode *immersive sticky* (`SYSTEM_UI_FLAG_IMMERSIVE_STICKY | FULLSCREEN | HIDE_NAVIGATION`) sehingga mendapat kanvas penuh 1280×800 tanpa lag kompositor tambahan milik `TextureView`.
- **Power & Wi-Fi:**
  - `WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON` selama streaming aktif.
  - `WifiManager.WifiLock(WIFI_MODE_FULL_HIGH_PERF, "RevDesk:StreamLock")` selama sesi aktif (dilepas di `onPause`/`onDestroy` agar baterai tidak bocor).
- **Network Thread:**
  - `Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)`
  - `DatagramSocket` dengan `setReceiveBufferSize(262144)` (256 KB) dan *pre-allocated* array byte + slot buffer reassembly (maks 2 slot aktif: *assembling* & *ready*, nol alokasi per paket untuk menghindari GC pause di RAM 1.5 GB).
- **Decoder (`MediaCodec`):**
  - Cari decoder hardware `video/avc` terlebih dahulu (lewat `MediaCodecList`, prioritaskan codec non-`OMX.google.*`); fallback software hanya jika hardware tidak tersedia, sambil memberi indikator peringatan di HUD.
  - Konfigurasi `MediaFormat`:
    - `KEY_MIME = "video/avc"`, `width = 1280`, `height = 800`
    - `KEY_PRIORITY = 0` (realtime)
    - `KEY_OPERATING_RATE = Short.MAX_VALUE` (API 23+; mencegah decoder *clock down*)
    - `csd-0` = SPS (Annex-B), `csd-1` = PPS (Annex-B)
  - Render langsung ke `Surface` (`mediaCodec.configure(format, surface, null, 0)`).
  - Drain loop output segera: `dequeueOutputBuffer(info, 0)` → `releaseOutputBuffer(outIdx, true)` (jika lebih dari 1 frame output sudah tersedia di saat bersamaan, render hanya yang terbaru dan `releaseOutputBuffer(oldIdx, false)` untuk frame usang).
- **HUD Kontrol Minimal (Tersembunyi Default):**
  - Ketuk dua kali (*double-tap*) atau tombol kecil transparan di sudut menampilkan panel overlay: status koneksi, mode (UDP/TCP), FPS aktual, RTT ping (ms), *drop count*, pilihan preset bitrate (`1.5` / `2.5` / `4.0` Mbps), pilihan FPS (`30` / `60`), dan tombol Disconnect.
  - *Single-screen connect UI* saat belum terhubung: daftar Mac terdeteksi (Bonjour), form manual `IP:Port`, kolom PIN 6 digit (diingat sementara di memori sesi; tidak disimpan *plaintext* lintas-sesi), dan pilihan mode `UDP (Low Latency)` / `TCP Fallback`.

---

## 5. Keamanan & Privasi

- **Pairing PIN 6 Digit:** Dihasilkan acak menggunakan `SecRandomCopyBytes` setiap kali `mac-host` dijalankan dan dicetak ke terminal Mac.
- **Anti-Eavesdropping PIN:** Autentikasi menggunakan `HMAC-SHA256` challenge-response dengan `nonce` acak 32 byte per koneksi. PIN tidak pernah dikirim *plaintext* di jaringan.
- **Rate-Limit Percobaan Auth:** Maksimal 5 kali gagal per IP sumber dalam 60 detik sebelum IP di-cooldown 30 detik (mencegah *brute force* PIN 6 digit di LAN).
- **Session Binding:** Setiap datagram UDP diverifikasi terhadap `sessionId` 64-bit milik sesi aktif dan IP pengirim; paket tak dikenal dibuang diam-diam.
- **Trade-off Enkripsi Payload Video (Keputusan Eksplisit):** Payload video UDP tidak dienkripsi untuk menghindari beban CPU software AES-GCM di ARMv7 SM-T285 (~2–5 ms/frame). Karena itu sistem ini **hanya direkomendasikan di Wi-Fi pribadi tepercaya**, dan terminal `mac-host` mencetak peringatan singkat saat startup.
- **Input Validation:** Semua frame TCP/UDP divalidasi panjang, `magic`, `version`, batas resolusi/FPS/bitrate, dan tidak ada alokasi array dinamis dari nilai header yang belum dibatasi.
- **Logging:** Hanya mencatat event status dan metrik numerik teknis (`fps`, `bitrate`, `dropCount`, `rttMs`). Tidak mencatat PIN (kecuali tampilan startup ke user), isi layar, atau data pribadi.

---

## 6. Penanganan Error & Edge Cases

| Kondisi | Perilaku yang Diharapkan |
|---|---|
| Izin *Screen Recording* macOS belum aktif | `mac-host` berhenti bersih dengan pesan langkah membuka *System Settings → Privacy & Security → Screen Recording*. |
| `CGVirtualDisplay` tidak tersedia / gagal dibuat | `mac-host` mencetak error spesifik (class/selector mana yang gagal) dan keluar dengan kode non-zero. |
| Paket UDP hilang di Wi-Fi 2.4 GHz | Client drop frame tak lengkap, set `awaitingKeyframe = true`, kirim `REQUEST_IDR` (throttle 150 ms), pulih di I-frame berikutnya. |
| Router memblokir UDP client-to-client | User bisa memilih `TCP Fallback` di UI connect Android; `ControlServer` mengirim `TCP_VIDEO_FRAME` lewat TCP `TCP_NODELAY` dengan kebijakan *drop frame lama* sebelum dikirim. |
| Wi-Fi putus sebentar / Mac sleep | Android tampilkan status *Reconnecting…* dengan backoff `1s → 2s → 4s` (berhenti di maks 4s); Mac menahan virtual display 15 detik sebelum melepasnya. |
| Hardware decoder SM-T285 menolak 60 fps | Android otomatis fallback memanggil `UPDATE_PARAMS(reqFps=30)` dan menampilkan `30 fps (fallback)` di HUD. |
| `Surface` dihancurkan saat rotasi / app ke background | Stop decoder & lepas `WifiLock` dengan aman; saat `onResume`, buat ulang decoder & kirim `REQUEST_IDR`. |
| Dua tablet mencoba konek bersamaan | MVP mendukung 1 client aktif; client kedua menerima `AUTH_FAIL(BUSY)` tanpa mengganggu sesi aktif. |

---

## 7. Strategi Verifikasi & Pengujian

1. **Unit Test — `mac-host` (`swift test`):**
   - Encode/decode header TCP & UDP (round-trip, endianness, invalid magic, oversized length).
   - Fragmentasi & boundary check tepat di kelipatan 1172 byte, 1 byte, dan payload kosong.
   - HMAC-SHA256 pairing (PIN benar, PIN salah, nonce berbeda, rate-limit 5 percobaan).
   - Throttling `REQUEST_IDR` (min 150 ms).
2. **Unit Test — `android-app` (JUnit):**
   - Parser/builder protokol byte-per-byte konsisten dengan vektor uji yang sama dengan Swift.
   - `FrameReassembler`: perakitan fragment acak (*out-of-order*), drop frame usang, deteksi gap → pemicu `needsIdr` & `awaitingKeyframe`, pemulihan setelah keyframe utuh.
   - Test alokasi/kapasitas buffer ketika paket korup atau `fragCount` melebihi batas (anti-OOM).
3. **Integration / Loopback Test di Mac:**
   - Menjalankan `mac-host` lokal, melakukan handshake autentikasi dengan client uji, memastikan `VIDEO_CONFIG` (SPS/PPS), stream H.264 Annex-B, dan `REQUEST_IDR` berjalan stabil, serta memverifikasi `CGVirtualDisplay` muncul di *System Settings → Displays* dan hilang bersih saat `SIGINT`/`SIGTERM`.
4. **Device Test Nyata di SM-T285 (LineageOS 14.1.1):**
   - Install APK via `adb` (hanya untuk pemasangan awal; pemakaian harian **full Wi-Fi**).
   - Verifikasi *auto-discovery* Bonjour dan *fallback* IP manual.
   - **Uji Latensi *Glass-to-Glass*:** buka *frame counter / stopwatch* milidetik di layar virtual Mac, foto layar Mac + tablet bersamaan untuk mengukur selisih aktual (target ~25–60 ms di 2.4 GHz dekat AP).
   - **Uji Stabilitas 30 Menit:** memutar gerakan kursor & scroll teks, memantau suhu tablet, pemakaian RAM, *drop count*, serta mematikan/menyalakan Wi-Fi tablet untuk memastikan auto-reconnect berjalan mulus.
   - **Review Akhir User:** verifikasi visual langsung di SM-T285 (ketajaman teks 1280×800, kenyamanan latensi, dan stabilitas reconnect).

---

## 8. Risiko yang Diketahui
- **`CGVirtualDisplay` private API:** bisa berubah di update macOS mayor di masa depan. Dimodelkan terisolasi di `VirtualDisplayManager.swift` agar mudah disesuaikan tanpa menyentuh capture/encoder/jaringan.
- **Kualitas Wi-Fi 2.4 GHz:** di ruangan dengan banyak router/Bluetooth 2.4 GHz, jitter bisa naik di atas 60 ms. Mitigasi yang disediakan: preset bitrate `1.5 Mbps`, opsi `30 fps`, dan fallback TCP jika UDP banyak drop.
- **Kompatibilitas hardware codec LineageOS 14.1 SM-T285:** beberapa build custom ROM Exynos/Spreadtrum/Snapdragon 410 memiliki quirk pada `MediaCodec` (misalnya kebutuhan Annex-B start code pada `csd-0`/`csd-1` atau batas 30 fps di 1280×800). Mitigasi: pakai **H.264 Baseline**, sertakan SPS+PPS inline di setiap keyframe, serta auto-fallback 60 → 30 fps.

---

## 9. Catatan Implementasi & Penyimpangan dari Desain (2026-12-24)

Semua butir di bawah sudah diimplementasikan, diuji (`swift test` 43 test, `android-app/test.sh`
23 + 5 test) dan dicoba di SM-T285 asli.

### 9.1 Mac host

| Desain awal | Implementasi | Alasan |
|---|---|---|
| `queueDepth = 1` | `queueDepth = 4` | `queueDepth` adalah ukuran pool surface, bukan antrean kirim. Dengan 1, ScreenCaptureKit kehabisan surface (satu dipegang untuk refinement, satu sedang di-encode, satu sedang dirender). Frame tetap langsung di-encode tanpa antrean. |
| Profil Baseline | **Constrained Baseline** (fallback Baseline) + `EnableLowLatencyRateControl` + `ReferenceBufferCount = 1` | Rate control low-latency Apple Silicon menjaga ukuran frame stabil; 1 ref frame memperkecil DPB. |
| — | SPS di-rewrite: VUI `max_num_reorder_frames = 0`, `max_dec_frame_buffering = max(1, refs)` | Petunjuk agar decoder tidak menahan frame. Decoder SM-T285 tetap menahan 1 frame (lihat 9.3). |
| Keyframe periodik 2 detik | 10 detik + IDR on-demand (throttle 150 ms) | Keyframe 1280x800 besar (~50–100 KB) dan memicu lonjakan di Wi-Fi 2.4 GHz. Pemulihan tetap lewat `REQUEST_IDR`. |
| Warna tidak ditentukan | BT.601 (matriks capture dan tag VUI sama) | Cocok dengan asumsi default decoder Android lama, jadi warna tidak bergeser. |
| Grace period 15 detik | Default: layar virtual hidup selama host berjalan (`--grace-seconds N` tetap ada) | macOS 27 menahan setiap layar baru dalam `.noChoiceMade` sampai user memilih Extend/Mirror. Melepas dan membuat ulang layar akan memunculkan pertanyaan itu lagi dan memindahkan jendela. |
| Mode tunggal non-HiDPI | Default non-HiDPI; `--hidpi` opsional | Teks lebih besar untuk yang membutuhkan. |
| TXT `name=<hostname>` | TXT `v`, `w`, `h`; nama ada di nama layanan `RevDesk @ <nama Mac>` | Nama layanan sudah tampil di daftar tablet. |
| — | Refinement idle: setelah 120 ms diam, frame terakhir di-encode ulang hingga 4 kali (jeda 60 ms) | Mempertajam teks yang buram saat gerakan. |
| — | **Pengulangan frame terakhir** (`flushRepeats = 2`, ~1,25 interval frame setelah perubahan terakhir, dan 1 kali setelah tiap refinement) | Decoder SM-T285 baru mengeluarkan frame N setelah frame N+1 tiba. Tanpa ini, perubahan terakhir (ketikan, posisi kursor, keyframe pemulihan) tertahan sampai refinement ~120 ms kemudian. Hasil ukur: ~106 ms → ~20–40 ms. |
| — | Power assertion `PreventUserIdleDisplaySleep` selama streaming | Layar Mac tidak tidur selama tablet menampilkannya. |
| Client kedua selalu BUSY | BUSY hanya bila tablet aktif berasal dari IP lain dan berkomunikasi dalam 4 detik terakhir; IP yang sama boleh langsung mengambil alih | Reconnect tablet yang sama setelah Wi-Fi berkedip tidak perlu menunggu timeout. |
| — | Setelah kirim gagal, P-frame tidak dikirim sampai IDR berikutnya | Tablet toh tidak bisa men-decode P-frame tanpa referensi, jadi bandwidth dialihkan ke keyframe. |
| — | `--test-pattern`: pola sintetis tanpa layar virtual dan tanpa rekam layar | Menguji Wi-Fi, decoder dan latensi tanpa izin Screen Recording, tanpa pertanyaan Extend, dan tanpa isi layar keluar dari Mac. |
| — | Peringatan Local Network | macOS 27 memblokir `sendto` UDP dengan `EHOSTUNREACH` bila aplikasi peluncur host tidak punya izin Local Network (TCP dan Bonjour tetap jalan). Host menulis langkah perbaikan sekali per sesi. |
| — | Tip AWDL di banner | AWDL memicu jeda Wi-Fi periodik (RTT terukur sampai ~118 ms). |
| — | Opsi diagnostik `--probe-display`, `--selftest-encode` | Menguji layar virtual dan encoder secara terpisah. |

### 9.2 Protokol

| Desain awal | Implementasi | Alasan |
|---|---|---|
| Batas `length` 65.536 untuk semua pesan TCP | `TCP_VIDEO_FRAME` dibatasi `13 + maxFrameBytes` (= 1.200.141); pesan lain tetap 65.536 | Keyframe lewat TCP bisa > 64 KB. `maxFrameBytes` = 1024 fragmen × 1172 B, sama dengan batas UDP. |
| `AUTH_FAIL` 1–3 | Ditambah `4 = RATE_LIMITED` | Tablet bisa membedakan PIN salah dari IP yang sedang di-cooldown. |
| Heartbeat tidak ditentukan | PING setiap 1 detik, link dianggap mati setelah 4 detik tanpa data | RTT di HUD responsif dan putus cepat terdeteksi. |

### 9.3 Aplikasi Android

| Desain awal | Implementasi | Alasan |
|---|---|---|
| Build Gradle/AGP atau CLI | CLI SDK: `aapt2` → `javac --release 8` → **D8 9.x dari `cmdline-tools/latest`** → `zipalign` → `apksigner` | D8 8.2 dari build-tools 34 crash (NPE) pada atribut `MethodParameters` buatan javac 21+. |
| Ikon vector | PNG mipmap (`tools/make_icons.py`) | Launcher API 25 gagal membuat badged icon dari vector. |
| TCP fallback hanya pilihan manual | Pilihan manual + **otomatis**: `VIDEO_CONFIG` diterima tetapi tidak ada byte UDP dalam 3 detik → sambung ulang lewat TCP | Menangani blokir UDP (Local Network macOS, router) tanpa campur tangan user. |
| `releaseOutputBuffer(idx, true)` | `releaseOutputBuffer(idx, System.nanoTime())`, hanya output terbaru | Sama-sama render segera; frame usang dilepas tanpa render. |
| — | HUD menambah `decode … ms (tahan N)` dan menulis baris HUD ke logcat tiap 5 detik (`adb logcat -s RevDesk`) | Membedakan decoder yang menahan frame dari yang lambat; memudahkan uji panjang. |
| — | Fallback 60 → 30 fps otomatis bila 3 kali input decoder penuh dalam 5 detik, atau bila decoder melaporkan 60 fps tidak didukung | Sesuai §6, dengan kriteria konkret. |

**Temuan perangkat (SM-T285, `OMX.sprd.h264.decoder`):**
- Probe `android-app/tools/decoder-probe.sh` (1 frame per langkah) menunjukkan frame N baru keluar setelah frame N+1 masuk, ~35–60 ms kemudian dalam mode ByteBuffer.
- Hasil itu tidak berubah oleh `level_idc` (3.0, 3.1, 4.0), oleh VUI `max_dec_frame_buffering = 1`, maupun oleh stream x264 dengan POC type 2.
- Saat gerakan terus-menerus 60 fps di Surface, waktu antre-ke-keluar ~44–49 ms (`tahan` ~3,5).
- Akibatnya, target ~25–60 ms *motion-to-photon* di §1 tidak tercapai dengan decoder ini. Perkiraan realistis *glass-to-glass* adalah ~70–110 ms, tergantung Wi-Fi; perlu dikonfirmasi dengan uji stopwatch (README, Checklist).

## 10. Kontrol Sentuh (2026-12-24, branch `feat/touch-input`)

Layar sentuh SM-T285 mengontrol Mac seperti mouse: ketuk = klik, ketuk dua kali = klik ganda, sentuh-geser = drag, tahan atau ketuk dua jari = klik kanan, geser dua jari = scroll yang mengikuti jari dengan momentum, ketuk tiga jari = HUD (lokal).

**Pembagian kerja.**
- **Tablet** (`TouchGestures.java`, Java murni yang diuji di desktop) mengenali gerakan, karena di sanalah waktu sentuhan diketahui dengan presisi. Ia baru mengirim klik saat jari diangkat dan baru memulai drag setelah touch slop terlewati, sehingga jari kedua tidak meninggalkan klik nyasar.
- **Host** (`InputInjector.swift`) hanya mengeksekusi perintah:
  - `CGEvent` mouse dengan `mouseEventClickState`; jumlah klik dihitung host memakai `NSEvent.doubleClickInterval` dan jarak ≤ 24 pt (`ClickCounter`);
  - scroll piksel kontinu dengan `scrollPhase` / `momentumPhase` seperti trackpad;
  - `localEventsSuppressionInterval = 0`, agar trackpad Mac tidak terkunci 0,25 detik setelah setiap event.
- Posisi dipetakan ke `CGDisplayBounds` layar virtual. Dalam mode mirror, posisi dipetakan ke layar yang dicerminkan.

**Negosiasi dan kompatibilitas.**
- Tablet meminta sentuh lewat bit `capabilities` di `HELLO`.
- Host menjawab `inputState` di `AUTH_OK`:
  - `unavailable` bila `--no-input` atau tablet tidak meminta;
  - `dryRun` bila `--test-pattern`: sentuhan hanya dicatat di log;
  - `needsPermission` tanpa izin Accessibility;
  - `active` bila semua syarat terpenuhi.
- Bila izin diberikan saat host berjalan, host (yang memeriksa tiap detik) mengirim `INPUT_STATUS active` tanpa sambung ulang.
- Host lama mengabaikan byte capabilities dan tidak mengirim `inputState`, sehingga tablet baru menganggapnya `unavailable`. Ketuk dua kali tetap membuka HUD.
- Tablet lama tidak mengirim capabilities, sehingga host baru tidak pernah mengirim `INPUT_STATUS` kepadanya.

**Latensi.**
- Sentuhan memakai jalur TCP_NODELAY yang sudah ada, satu pesan 14–17 byte per sampel.
- `View.requestUnbufferedDispatch` mematikan batching dan *resampling* sentuhan Android ke vsync. Tanpanya ada tambahan hingga 16 ms, dan posisi akhir drag diekstrapolasi beberapa piksel melewati jari.

**Izin dan keamanan.**
- Memposting event membutuhkan izin Accessibility untuk aplikasi peluncur host. Host meminta sekali per jalan via `CGRequestPostEventAccess()`.
- Perintah sentuh hanya diterima setelah autentikasi dan hanya dari client yang memintanya.
- Ancaman yang tetap ada sama dengan video: kanal tidak terenkripsi, dan PIN 6 digit bisa ditebak offline dari handshake yang disadap. Akibatnya kini lebih besar (kontrol Mac), maka README menyarankan `--no-input` di jaringan yang tidak dipercaya.
- Perbaikan yang bisa dilakukan berikutnya: pertukaran kunci (mis. ECDH + PIN sebagai PAKE) dan enkripsi kanal kontrol.

**Verifikasi.**
- Unit test:
  - `swift test`: 53 test, termasuk `ClickCounter`, `InputMapping` dan vektor bersama payload input;
  - `android-app/test.sh`: 24 + 6 + 19 test, termasuk loopback negosiasi sentuh dan 19 skenario gerakan (momentum, pinch, jari terangkat, cancel, dan tanpa drift pembulatan).
- Di SM-T285, terhadap host `--test-pattern` (dry run), lewat `adb shell input` dan `tools/touch-probe.sh`:
  - koordinat tepat 1:1;
  - tap, klik ganda (`klik ke-2`), drag, long press, ketuk dua jari (klik kanan di titik tengah), scroll (−300 pt tepat), flick dengan momentum, dan pinch (tidak ada aksi);
  - ketuk tiga jari membuka dan menutup HUD;
  - tablet baru terhadap host lama: layar jalan, `sentuh: tidak didukung host`, dan ketuk dua kali tetap membuka HUD.
- Sudah dicek: `NSEvent(cgEvent:)` membaca `wheel1 = +dy` sebagai `scrollingDeltaY` positif (konten turun searah jari), dengan fase yang benar.
**Swipe tiga jari (2026-12-24).**
- Tablet mengenali geser 3 jari dengan ambang `max(3 * touchSlop, 40 dp)` pada sumbu dominan, dan mengirim `INPUT_SWIPE` sekali per gerakan lalu beralih ke `IGNORING` sehingga saat jari diangkat tidak memicu HUD (`toggleHud()` tetap hanya untuk ketuk 3 jari yang diam).
- Host (`InputInjector.swift`) memindahkan kursor ke layar tujuan (agar Mission Control / Spaces aktif di display RevDesk) lalu mengirim shortcut macOS standar via `CGEvent` dengan sumber `.hidSystemState` (`kVK_Control` ditekan terpisah sebagai event sendiri + arrow key dengan `[.maskControl, .maskNumericPad, .maskSecondaryFn]`):
  - atas → `Ctrl+↑` (`126`, Mission Control);
  - bawah → `Ctrl+↓` (`125`, App Exposé);
  - kiri → `Ctrl+→` (`124`, Space kanan — searah trackpad Mac);
  - kanan → `Ctrl+←` (`123`, Space kiri).
- Catatan: pemetaan shortcut mengasumsikan *System Settings → Keyboard Shortcuts → Mission Control* default aktif (`32`, `33`, `79`, `81`).

**Mode Trackpad relatif vs Mode Sentuh (2026-12-24).**
- Tablet menyediakan dua mode yang bisa ditukar langsung dari tombol **Mode: Trackpad / Mode: Sentuh** di HUD (ketuk 3 jari), default **Trackpad**.
- Dalam **Mode Trackpad**, sentuhan 1 jari tidak melompatkan kursor: `MSG_INPUT_MOVE_REL (0x11)` menggerakkan kursor relatif (`scale 1.25×`, bebas melintasi semua display online lalu di-clamp ke display terdekat); klik dan scroll memakai `POINTER_DOWN_HERE (3)` / `POINTER_UP_HERE (4)` dan `SCROLL_BEGAN_AT_CURSOR (7)` di posisi kursor macOS saat ini; *tap-then-drag* (jeda ≤ 280 ms) menahan tombol kiri untuk drag jendela atau blok teks.
- Dalam **Mode Sentuh**, perilaku absolut sebelumnya tetap utuh tanpa perubahan.

**Keyboard virtual tablet (2026-12-24).**
- Compose bar melayang di atas soft keyboard Android (`Dialog` bottom-gravity `ADJUST_RESIZE` tanpa dim + `FLAG_NOT_TOUCH_MODAL`, sementara `MainActivity` memakai `SOFT_INPUT_ADJUST_NOTHING` agar `SurfaceView` tidak berubah ukuran/bergeser di Android 7.1 `IMMERSIVE_STICKY`), dibuka dari tombol `⌨` di pojok kanan bawah dan bisa diaktifkan/dimatikan dari HUD ketuk 3 jari maupun panel sambung.
- Teks diketik & dipratinjau dulu di tablet, lalu dikirim via `INPUT_TEXT (0x12)` saat user menekan **Kirim** (`kbdInput` langsung dikosongkan dan tidak pernah di-log maupun disimpan ke disk). Host memecah Unicode ke chunk ≤ 16 UTF-16 unit (aman untuk emoji/surrogate pair) dan mengubah `\r\n`/`\n` menjadi event `Return`. Tombol `↵` / `⌫` memakai `INPUT_KEY (0x13)`.
- Setelah klik kiri dari tablet (bukan drag), host menunggu 90 ms lalu mengecek metadata AX elemen yang fokus (`AXRole`, `AXSubrole`, `AXEnabled`, `AXEditableAncestor` — tanpa membaca `kAXValueAttribute`). Jika elemen dapat diedit, host mengirim `SHOW_KEYBOARD (0x14)` sehingga *compose bar* terbuka otomatis saat mode keyboard aktif; tombol `⌨` tetap tersedia untuk input berbasis canvas yang tidak mengekspos metadata AX.
