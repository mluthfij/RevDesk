# Desain Sistem: SM-T285 Wireless Second Monitor (macOS → Android)

Tanggal: 2026-12-23
Status: Draft untuk review user
Target Perangkat:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1, API 25), RAM 1.5 GB, layar **1280×800 (16:10)**, Wi-Fi **2.4 GHz saja (`802.11 b/g/n`)**

---

## 1. Tujuan & Batasan Utama

Menjadikan SM-T285 sebagai **Extended Display** nirkabel (Wi-Fi LAN saja, tanpa kabel saat pemakaian harian) untuk MacBook Pro M1 Pro dengan latensi serendah mungkin yang realistis dicapai di atas Wi-Fi 2.4 GHz.

**Batasan & Realita Teknis:**
- **Target latensi:** **~25–60 ms** *motion-to-photon* pada jaringan 2.4 GHz bersih (latensi 0 ms murni secara fisika mustahil di Wi-Fi, sehingga desain difokuskan untuk menghilangkan seluruh *buffering*, *reordering*, *power-save*, dan konversi warna yang bisa dihindari).
- **MVP Display-Only:** Belum mencakup input sentuh (*touch* → klik mouse macOS) agar komponen tetap minimal dan tidak memerlukan izin *Accessibility* di macOS. Tipe pesan kontrol tetap menyediakan ruang ekspansi di masa depan tanpa merombak protokol.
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
│  CGVirtualDisplay (1280×800 @ 60 Hz)        │                                  │  NsdManager (_tabmon._tcp.) / Manual IP    │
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
│  Bonjour Advertiser (_tabmon._tcp.)         │                                  │           │ (zero-copy)                    │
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
│   ├── Sources/TabMonHost/
│   │   ├── main.swift                # Entrypoint CLI, argumen, lifecycle, graceful shutdown
│   │   ├── Protocol.swift            # Framing TCP/UDP, konstanta, HMAC-SHA256 pairing
│   │   ├── VirtualDisplayManager.swift # Wrapper Obj-C runtime CGVirtualDisplay
│   │   ├── ScreenCaptureService.swift  # SCStream NV12, queueDepth=1, showsCursor=true
│   │   ├── VideoEncoder.swift        # VideoToolbox H.264 low-latency encoder
│   │   ├── ControlServer.swift       # TCP listener, Bonjour, auth, IDR throttle, HB
│   │   ├── UdpVideoSender.swift      # Fragmentasi MTU 1200 B, DSCP EF, optional TCP fallback
│   │   └── HostSession.swift         # Orkestrasi display ↔ capture ↔ encoder ↔ network
│   └── Tests/TabMonHostTests/
│       └── ProtocolTests.swift       # Unit test framing, fragmentasi, HMAC, IDR throttle
└── android-app/                      # Aplikasi Android ringan (Java, Views murni)
    ├── AndroidManifest.xml
    ├── res/                          # Layout minimal + overlay HUD + tema fullscreen
    ├── src/main/java/com/tabmon/client/
    │   ├── Protocol.java             # Framing TCP/UDP, HMAC-SHA256, konstanta (sinkron Mac)
    │   ├── DiscoveryClient.java      # NsdManager (_tabmon._tcp.) + manual IP
    │   ├── ControlClient.java        # TCP handshake, heartbeat, IDR request, auto-reconnect
    │   ├── FrameReassembler.java     # Pre-allocated reassembly buffer & gap detection
    │   ├── UdpVideoReceiver.java     # Socket UDP low-delay, thread URGENT_DISPLAY
    │   ├── H264DecoderRenderer.java  # MediaCodec -> SurfaceView (zero-copy, immediate render)
    │   └── MainActivity.java         # Fullscreen sticky, WiFi lock, WakeLock, HUD setting
    └── src/test/java/com/tabmon/client/
        └── ProtocolAndReassemblerTest.java
```

---

## 3. Spesifikasi Protokol Biner (v1)

Semua integer multi-byte menggunakan **big-endian (network byte order)**.

### 3.1 Discovery
- Mac mempublikasikan layanan Bonjour/mDNS:
  - Service type: `_tabmon._tcp.`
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
| `0x03` | `AUTH_PROOF` | Client → Host | `hmac: 32B` (`HMAC-SHA256(key=UTF8(pin6digit), msg=nonce || "tabmon-v1")`) |
| `0x04` | `AUTH_OK` | Host → Client | `sessionId: uint64`, `actualWidth: uint16`, `actualHeight: uint16`, `actualFps: uint8`, `transportMode: uint8` (`0=UDP`, `1=TCP`) |
| `0x05` | `AUTH_FAIL` | Host → Client | `reasonCode: uint8` (`1=BAD_PIN`, `2=BAD_VERSION`, `3=BUSY`), lalu koneksi ditutup |
| `0x06` | `VIDEO_CONFIG` | Host → Client | `spsLen: uint16`, `sps: B[]`, `ppsLen: uint16`, `pps: B[]` (Annex-B atau raw NAL tanpa start code; dipilih **raw NAL tanpa start code**, Android menambahkan `00 00 00 01` saat memfeed ke `MediaCodec` agar konsisten) |
| `0x07` | `REQUEST_IDR` | Client → Host | `lastGoodSeq: uint32` |
| `0x08` | `UPDATE_PARAMS` | Client → Host | `reqFps: uint8`, `reqBitrateKbps: uint16` (validasi server: fps ∈ {30, 60}, bitrate ∈ [1000, 6000] kbps) |
| `0x09` | `PING` | Dua arah | `timestampMs: uint64` |
| `0x0A` | `PONG` | Dua arah | `timestampMs: uint64` (untuk estimasi RTT di HUD) |
| `0x0B` | `TCP_VIDEO_FRAME` | Host → Client | Hanya jika `transportMode = TCP`: `frameSeq: uint32`, `flags: uint8` (`bit0=KEYFRAME`), `ptsUs: uint64`, `nalData: B[]` |
| `0x0C` | `DISCONNECT` | Dua arah | Kosong (penutupan bersih) |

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
  - `WifiManager.WifiLock(WIFI_MODE_FULL_HIGH_PERF, "TabMon:StreamLock")` selama sesi aktif (dilepas di `onPause`/`onDestroy` agar baterai tidak bocor).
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
