# Desain Sistem: Streaming Audio Nirkabel RevDesk (macOS → SM-T285)

Tanggal: 2026-12-24
Status: Diimplementasikan (2026-12-24), menunggu uji perangkat akhir oleh pengguna
Relasi: Melengkapi [2026-12-23-sm-t285-second-monitor-design.md](2026-12-23-sm-t285-second-monitor-design.md)
Target Perangkat:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1.2, API 25), RAM 1.5 GB, Wi-Fi **2.4 GHz saja (`802.11 b/g/n`)**

---

## 1. Tujuan, Keputusan Produk & Batasan

Menambahkan mode agar **audio sistem MacBook** dapat ikut terdengar di speaker/headphone tablet **RevDesk** lewat Wi-Fi LAN yang sama, dengan latensi rendah dan bisa diaktifkan atau dinonaktifkan kapan saja.

**Keputusan yang disetujui:**
- **Sumber audio:** `ScreenCaptureKit` bawaan macOS (`capturesAudio = true`, `excludesCurrentProcessAudio = true`). Tidak perlu driver virtual (seperti BlackHole) dan **speaker Mac tetap dapat menyala** (pengguna mengecilkan/mute volume Mac secara manual bila tidak ingin suara dobel).
- **Cakupan audio:** Seluruh audio sistem Mac, karena macOS tidak memisahkan routing audio per layar virtual.
- **Kontrol aktif/nonaktif:** Dari **tablet saja** (checkbox di panel sambung + tombol di HUD 3 jari). Host Mac selalu siap menangkap dan mengirim audio ketika tablet memintanya, serta langsung menghentikan capture audio saat tablet mematikannya.
- **Kondisi awal (default):** **Mati**, disimpan di `SharedPreferences` tablet agar pengguna tidak mengirim audio tanpa enkripsi atau memakan bandwidth Wi-Fi 2.4 GHz tanpa sengaja.
- **Codec:** **IMA-ADPCM 4-bit, 48 kHz, stereo** (~384–396 kbps). Dipilih dibanding AAC-LC (lebih kompleks, butuh `MediaCodec` audio terpisah, latensi 40–80 ms) dan PCM mentah (1,54 Mbps terlalu berat untuk Wi-Fi 2.4 GHz).
- **Nol dependensi eksternal** di Mac maupun Android, dan tidak memerlukan izin `RECORD_AUDIO` di Android.

**Batasan keamanan & privasi:**
- Sama seperti video, sentuhan, dan teks keyboard, paket audio dikirim **tanpa enkripsi** di Wi-Fi lokal. Dipakai hanya di jaringan rumah tepercaya; peringatan keamanan di panel sambung diperbarui untuk menyebut audio.
- Log host dan client tidak boleh merekam isi sampel audio.

---

## 2. Arsitektur & Alur Data

```text
Mac Host (mac-host/)                                    Wi-Fi 2.4 GHz        Android Client (android-app/)
────────────────────                                    ─────────────        ─────────────────────────────
ScreenCaptureService                                                         UdpVideoReceiver (demux magic)
  SCStream (.audio → serial audioQueue)                                        • "TV" → FrameReassembler (video)
        │ (Float32 planar / Float32 / Int16)                                   • "TA" → AudioPlayer (non-blocking)
        ▼                                                                           │
AudioEncoder (RevDeskHostLib)                                                        │  atau TCP fallback:
  • Konversi ke Int16 stereo 48 kHz                                                 │  ControlClient → AudioPlayer
  • Chunk tetap 960 frame (20 ms)                                                   ▼
  • Lewati chunk hening total (semua sampel == 0)                            Bounded drop-oldest queue
        │                                                                      (maks. 6 paket = 120 ms)
        ▼                                                                           │
ImaAdpcmCodec (RevDeskCore, murni)                                                   ▼
  • Encode self-contained packet (978 B payload)                             ImaAdpcmDecoder (Java murni)
        │                                                                           │
        ├─ UDP (utama): UdpVideoSender ("TA" + header, 990 B,               ▼
        │    1x non-blocking sendto, DSCP EF 0xB8) ─────────────────────────► AudioTrack (MODE_STREAM,
        └─ TCP (cadangan): ControlServer (MSG_TCP_AUDIO_FRAME,                 48 kHz, stereo, PCM 16-bit,
             batas inflight 96 KB + 16 KB) ──────────────────────────────────► THREAD_PRIORITY_URGENT_AUDIO)
```

### Komponen & Tanggung Jawab

| Komponen | Lokasi | Peran |
|---|---|---|
| `ImaAdpcmCodec` + tipe protokol audio | `mac-host/Sources/RevDeskCore/Protocol.swift` dan `ImaAdpcmCodec.swift` | Encode/decode IMA-ADPCM 4-bit murni, header paket UDP `"TA"` & `AudioFrame`, konstanta dan validasi ketat (unit-testable tanpa capture/socket). |
| `AudioEncoder` | `mac-host/Sources/RevDeskHostLib/AudioEncoder.swift` | Membaca `CMSampleBuffer` audio dari `ScreenCaptureKit` (membaca `AudioStreamBasicDescription`: mendukung Float32 non-interleaved planar, Float32 interleaved, dan Int16 interleaved), mengumpulkan tepat `960` sample frame per kanal (`20 ms` pada `48 kHz`), melewati chunk yang seluruh sampelnya bernilai `0` (digital silence), lalu memanggil `ImaAdpcmCodec.encode`. |
| `ScreenCaptureService` | `mac-host/Sources/RevDeskHostLib/ScreenCaptureService.swift` | Menambah `audioQueue` serial terpisah (`qos: .userInteractive`), properti `capturesAudio`, dan method `setAudioEnabled(_:)`. Mengatur `config.sampleRate = 48_000`, `config.channelCount = 2`, `config.excludesCurrentProcessAudio = true`. |
| `UdpVideoSender` | `mac-host/Sources/RevDeskHostLib/UdpVideoSender.swift` | Menambah `sendAudio(datagram:)` ke socket BSD yang sama (DSCP EF `0xB8`, port UDP tablet yang sama). Hanya `1x sendto()` non-blocking tanpa retry loop agar audio tidak pernah menahan thread video atau antrean driver. |
| `ControlServer` | `mac-host/Sources/RevDeskHostLib/ControlServer.swift` | Menangani `MSG_SET_AUDIO`, mengirim `MSG_AUDIO_STATUS`, dan menyediakan `sendTcpAudioFrame(...)` dengan batas inflight `maxTcpAudioInflightBytes = maxTcpInflightBytes + 16_384` (112 KB) agar keyframe video tidak langsung mematikan audio tetapi antrean TCP tetap terbatas. |
| `HostSession` | `mac-host/Sources/RevDeskHostLib/HostSession.swift` | Menyimpan status `audioRequested` per sesi client (reset ke `false` saat sesi baru/putus), menyalakan/mematikan capture audio di `ScreenCaptureService`, menjaga `audioSeq`, dan merutekan paket ke `UdpVideoSender` atau `ControlServer`. |
| `ImaAdpcmDecoder` | `android-app/src/main/java/com/revdesk/client/ImaAdpcmDecoder.java` | Decoder IMA-ADPCM 4-bit Java murni (tanpa import `android.*`), menulis PCM 16-bit stereo ke buffer `short[]` yang dipakai ulang. |
| `AudioPlayer` | `android-app/src/main/java/com/revdesk/client/AudioPlayer.java` | Antrean ring/FIFO terbatas **6 paket (120 ms)** yang membuang paket tertua saat penuh (non-blocking pada `enqueue`), thread `revdesk-audio` (`Process.THREAD_PRIORITY_URGENT_AUDIO`), *jitter buffer* awal **2 paket (40 ms)** saat start atau setelah jeda hening/underrun, lalu menulis ke `AudioTrack` (`USAGE_MEDIA` / `CONTENT_TYPE_MUSIC`, `48 kHz`, `CHANNEL_OUT_STEREO`, `ENCODING_PCM_16BIT`, `MODE_STREAM`, ukuran buffer `max(minBufferSize, 4 * 960 * 4)` byte). |
| `UdpVideoReceiver` | `android-app/src/main/java/com/revdesk/client/UdpVideoReceiver.java` | Memeriksa 2 byte pertama tiap datagram: `"TV"` tetap ke `FrameReassembler`, `"TA"` diteruskan ke `AudioCallback` (hanya menyalin byte ke antrean `AudioPlayer`, tanpa operasi blocking). |
| `ControlClient` & `Protocol` | `android-app/src/main/java/com/revdesk/client/{ControlClient,Protocol}.java` | Menambah `CAP_AUDIO`, `MSG_SET_AUDIO`, `MSG_TCP_AUDIO_FRAME`, `MSG_AUDIO_STATUS`, `AUDIO_*`, `sendSetAudio(boolean)`, dan parsing header audio. |
| `MainActivity`, `activity_main.xml`, `strings.xml` | `android-app/` | Checkbox **"Putar audio Mac di tablet"** di panel sambung, tombol **`Audio: Aktif` / `Audio: Mati`** di HUD 3 jari, status ringkas `audio: ...` di teks HUD, serta integrasi lifecycle (`onPause`, `onDestroy`, disconnect, reconnect). |

---

## 3. Spesifikasi Wire Protocol (v1, Backward-Compatible)

Semua integer multi-byte berformat **big-endian**, sinkron byte-for-byte antara `Protocol.swift` dan `Protocol.java`.

### 3.1 Capability & Negosiasi
- **`HELLO` byte 10 (`capabilities`):**
  - Bit `0` (`0x01`): `CAP_TOUCH_INPUT` (sudah ada).
  - Bit `1` (`0x02`): `CAP_AUDIO` (baru). Host lama mengabaikan bit yang tidak dikenal.
- **`AUTH_OK` byte 15 opsional (`audioState`):**
  - Panjang `AUTH_OK` naik dari 15 ke 16 byte (`length >= 14` tetap diterima).
  - Client lama mengabaikan byte 15; host lama tidak mengirim byte 15 → dibaca client sebagai `AUDIO_UNAVAILABLE (0)`.
- **Nilai `AudioState` (`UInt8`):**
  - `0 = unavailable` — host lama, mode `--test-pattern`, client tidak mengirim `CAP_AUDIO`, atau capture audio gagal dimulai.
  - `1 = off` — host mendukung audio, saat ini dimatikan oleh tablet.
  - `2 = active` — host sedang menangkap dan mengirim audio.
  - Nilai masa depan yang tidak dikenal dibaca sebagai `unavailable`.

### 3.2 Control Messages Baru (TCP)

| Kode | Nama | Arah | Payload |
|---|---|---|---|
| `0x15` | `MSG_SET_AUDIO` | Tablet → Host | 1 byte: `0 = off`, `1 = on`. Nilai lain ditolak (`invalidValue`). |
| `0x16` | `MSG_TCP_AUDIO_FRAME` | Host → Tablet | 1 `AudioFrame` (format sama persis dengan payload UDP audio setelah header 12 byte). |
| `0x17` | `MSG_AUDIO_STATUS` | Host → Tablet | 1 byte: `AudioState` (`0`, `1`, atau `2`). |

`ControlServer.fromClient` hanya menerima `.setAudio` dari client; `.tcpAudioFrame` dan `.audioStatus` ditolak bila dikirim dari client. `ControlFrameReader.java` menaikkan batas `type` dari `MSG_SHOW_KEYBOARD (0x14)` ke `MSG_AUDIO_STATUS (0x17)`. Batas `MAX_TCP_PAYLOAD` tetap `65_536` byte (jauh di atas 978 byte `AudioFrame`).

### 3.3 Datagram UDP Audio & Format `AudioFrame`

Header UDP audio (12 byte, di port UDP tablet yang sama dengan video):

```text
Offset  Size  Field
0       2     magic = "TA" (0x54, 0x41)
2       1     version = 0x01
3       1     flags = 0x00 (reserved)
4       8     sessionId (u64)
12      ...   AudioFrame
```

Format `AudioFrame` (identik pada UDP dan payload `MSG_TCP_AUDIO_FRAME`):

```text
Offset  Size  Field
0       4     seq (u32, wrapping counter per sesi)
4       2     sampleRate (u16, 48000 pada v1)
6       1     channels (u8, harus 2 pada v1)
7       1     flags (u8, 0x00 reserved)
8       2     sampleCount (u16, jumlah frame per kanal; 1..1024, default 960 = 20 ms @ 48 kHz)
10      4*C   per-channel initial state (C = 2 → 8 byte):
                predictor: i16 (sampel PCM16 tepat sebelum frame 0)
                stepIndex: u8  (0..88)
                reserved:  u8  (0x00)
18      N     data nibble: ceil(sampleCount * channels / 2) byte
```

Untuk `channels = 2` dan `sampleCount = 960`:
- Ukuran `data nibble` = `960 * 2 / 2 = 960` byte.
- Pengemasan stereo: 1 byte per frame `i` (`0 ..< sampleCount`), **low nibble (`byte & 0x0F`) = kanal kiri (L)**, **high nibble (`(byte >> 4) & 0x0F`) = kanal kanan (R)**.
- Total `AudioFrame` = `10 + 8 + 960 = 978` byte.
- Total datagram UDP = `12 + 978 = 990` byte (selalu di bawah `maxUdpDatagram = 1_200` byte, nol fragmentasi IP).
- Laju data saat aktif (non-hening): `990 × 50 paket/dtk = 49,5 KB/dtk ≈ 396 kbps`.

### 3.4 Algoritma IMA-ADPCM (Baku & Deterministik)
- Menggunakan tabel standar DVI/IMA-ADPCM `indexTable[16]` dan `stepTable[89]`.
- Untuk setiap kanal, state `(predictor, stepIndex)` diinisialisasi di awal paket dari sampel yang tersimpan di header (atau direset ke `(0, 0)` pada awal encoding sesi, lalu dilanjutkan antar paket agar tidak ada lonjakan gelombang di batas paket; namun **decoder** selalu memakai state dari header paket sehingga tiap paket tetap 100% mandiri saat terjadi packet loss).
- `predictor` diklem ke `[-32768, 32767]` dan `stepIndex` diklem ke `[0, 88]` pada setiap sampel.
- Header `AudioFrame` valid bila: `sampleRate == 48_000` pada v1 (decoder menolak rate/channel selain yang didukung tanpa crash), `channels == 2`, `1 <= sampleCount <= 1024`, seluruh `stepIndex <= 88`, dan panjang byte payload tepat sama dengan `10 + 4 * channels + (sampleCount * channels + 1) / 2` (untuk stereo 960 frame: `978` byte).

---

## 4. Perilaku Runtime, Transisi State & Penanganan Error

1. **Saat Connect:**
   - Tablet selalu mengirim `CAP_AUDIO` di `HELLO` agar tombol toggle HUD dapat dipakai kapan saja selama host mendukungnya.
   - Jika `AUTH_OK.audioState` bukan `AUDIO_UNAVAILABLE` dan checkbox **"Putar audio Mac di tablet"** aktif, tablet langsung mengirim `MSG_SET_AUDIO(1)`.
   - Jika tablet melakukan **reconnect** (Wi-Fi blip), `audioRequested` di host reset ke `false`; tablet mengirim ulang `MSG_SET_AUDIO(1)` setelah `AUTH_OK` apabila toggle audio masih aktif.
2. **Toggle Audio Live (HUD 3 jari):**
   - Ketuk tombol `Audio: Mati` → simpan `audio_enabled = true`, kirim `MSG_SET_AUDIO(1)`, mulai `AudioPlayer` saat `AUDIO_STATUS(active)` diterima (atau langsung siap menerima paket).
   - Ketuk tombol `Audio: Aktif` → simpan `audio_enabled = false`, kirim `MSG_SET_AUDIO(0)`, hentikan & lepas `AudioTrack` segera di tablet; host mematikan `capturesAudio` dan mengirim `AUDIO_STATUS(off)`.
3. **Live toggle di `ScreenCaptureService`:**
   - Host mencoba memperbarui `SCStream` dengan `updateConfiguration(makeConfiguration())`.
   - Jika `SCStream` belum menambahkan output `.audio`, `addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)` dipanggil saat pertama kali audio diaktifkan (atau dikelola dengan flag `audioOutputAdded` agar tidak duplikat).
   - Jika `updateConfiguration` atau `addStreamOutput` melempar error saat stream aktif, host fallback menghentikan dan memulai ulang `SCStream` sekali dengan konfigurasi `capturesAudio` terbaru. Jika tetap gagal, host mencatat warning, menjaga video tetap berjalan, dan mengirim `MSG_AUDIO_STATUS(unavailable)`.
4. **Hening, Gap, & Antrean:**
   - `AudioEncoder` melewati chunk 960 frame yang seluruh sampel Int16-nya `0` (digital silence). Ketika suara kembali muncul, `audioSeq` melompat secara wajar; `AudioPlayer` melihat jeda / queue kosong, kembali mengisi jitter buffer 2 paket (`40 ms`) lalu memutar tanpa pop.
   - Bila paket UDP hilang atau datang tidak berurutan (`seqDiff(seq, lastSeq) <= 0`), paket lama dibuang; bila `seqDiff > 1`, `AudioPlayer` tetap mendecode paket baru dari header `predictor`/`stepIndex`-nya sendiri (tanpa menunggu keyframe).
   - Bila antrean `AudioPlayer` mencapai `6` paket (misalnya karena Wi-Fi tersendat sementara), paket paling lama dibuang sebelum paket baru masuk sehingga delay audio maksimal tetap terkendali (~120 ms) dan tidak menumpuk.
5. **Lifecycle Tablet & Host:**
   - `onPause`, `onDestroy`, tombol `Putuskan`, atau `ControlClient` fatal error: tablet mengirim `DISCONNECT`, menghentikan `AudioPlayer`, dan melepas `AudioTrack`.
   - Saat sesi client berakhir di host (atau `shutdown`), `capturesAudio` diset ke `false`, buffer `AudioEncoder` direset, dan `audioSeq` direset ke `0`.
   - Pada mode `--test-pattern` (tanpa `SCStream`), host selalu menjawab `AUDIO_UNAVAILABLE`.
6. **Kompatibilitas dengan Host/APK Lama:**
   - APK baru + host lama: `AUTH_OK` hanya 14/15 byte → `audioState = unavailable`, tombol `hudAudio` disembunyikan, teks HUD menampilkan `audio: tidak didukung host`.
   - APK lama + host baru: APK lama tidak mengirim `CAP_AUDIO`, jadi host tidak mengaktifkan audio dan tidak mengirim `MSG_AUDIO_STATUS` maupun `MSG_TCP_AUDIO_FRAME` (dan `AUTH_OK` tetap aman dibaca karena APK lama hanya membaca 14/15 byte pertama dan mengabaikan byte 15).

---

## 5. UI Tablet

- **Panel sambung (`activity_main.xml`, `strings.xml`):**
  - Bagian baru **Audio** (di bawah **Sentuh**): checkbox `audioCheck` berlabel **"Putar audio Mac di tablet"** (default tidak dicentang).
  - Memperbarui `security_hint` agar menyebut `"Video, audio, sentuhan, dan teks keyboard dikirim tanpa enkripsi..."`.
  - Memperbarui `usage_hint` agar menyebut tombol toggle audio di HUD 3 jari.
- **HUD 3 jari:**
  - Tombol `hudAudio` (`Audio: Aktif` / `Audio: Mati`) tampil hanya ketika host mendukung audio (`audioState != AUDIO_UNAVAILABLE`).
  - Baris teks `hudText` menampilkan `audio: aktif`, `audio: mati`, atau `audio: tidak didukung host`.

---

## 6. Rencana Pengujian & Verifikasi

1. **Unit test Swift (`mac-host/Tests/RevDeskCoreTests/`):**
   - `ImaAdpcmCodec`: round-trip gelombang sinus (SNR/selisih maksimum wajar untuk ADPCM 4-bit), nilai ekstrem `-32768` / `32767` tanpa overflow, pemisahan kanal L vs R, deteksi chunk hening total.
   - Paket audio UDP `"TA"` dan `AudioFrame` TCP: encode/decode simetris, penolakan magic/versi salah, `channels != 2`, `sampleCount == 0` atau `> 1024`, `stepIndex > 88`, payload terpotong/berlebih.
   - Golden test vector tetap (array byte heksadesimal + output PCM16 yang diharapkan) yang disalin identik ke test Java untuk membuktikan interoperabilitas Swift ↔ Java byte-for-byte.
   - Backward-compat `HelloPayload` (`CAP_AUDIO`), `AuthOkPayload` (14, 15, dan 16 byte), `SetAudioPayload`, `AudioStatusPayload`, dan penolakan `SET_AUDIO` dengan byte invalid.
2. **Unit test Java (`android-app/test.sh`):**
   - `ImaAdpcmDecoderTest`: memvalidasi golden vector identik dengan Swift, pemisahan L/R, dan penolakan paket invalid.
   - `ProtocolTest`: round-trip `CAP_AUDIO`, `MSG_SET_AUDIO`, `MSG_AUDIO_STATUS`, `MSG_TCP_AUDIO_FRAME`, `AUTH_OK` 14/15/16 byte, dan validasi magic `"TA"`.
   - `ClientLoopbackTest`: handshake dengan `CAP_AUDIO`, pengiriman `MSG_SET_AUDIO(1/0)`, penerimaan `MSG_AUDIO_STATUS`, dan penerimaan `MSG_TCP_AUDIO_FRAME`.
3. **Build & Uji Perangkat Nyata (`SM-T285`):**
   - `cd mac-host && swift test && swift build -c release --product revdesk-host && bash build-app.sh`
   - `bash android-app/test.sh && bash android-app/build.sh`
   - Pasang APK ke SM-T285 (`adb install -r android-app/build/RevDesk-SM-T285.apk`).
   - Checklist uji manual di perangkat:
     - Default awal audio mati; video & kontrol sentuh tetap normal.
     - Nyalakan audio dari panel sambung dan putar video/YouTube di Mac → suara terdengar jelas di tablet tanpa delay mengganggu dan tanpa patah-patah video.
     - Matikan/nyalakan audio live lewat tombol HUD 3 jari → audio berhenti/jalan kembali tanpa reconnect.
     - Uji di mode TCP cadangan (host CLI Terminal saat ini) dan di mode UDP (`RevDesk.app` bila sudah diberi izin Jaringan Lokal).
     - Uji `onPause` (tekan Home) dan kembali lagi → `AudioTrack` dilepas bersih saat pause dan audio tersambung ulang saat kembali.
     - Cek `adb logcat -s RevDesk` memastikan tidak ada spam error atau kebocoran memori / CPU tinggi.
