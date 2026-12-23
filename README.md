# TabMon: SM-T285 sebagai layar kedua MacBook lewat Wi-Fi

TabMon menjadikan Samsung Galaxy Tab A 7.0 (SM-T285, LineageOS 14.1 / Android 7.1.2) sebagai
**layar kedua (extended display)** untuk MacBook Pro M1 Pro, sepenuhnya lewat Wi-Fi. Kabel USB
hanya dipakai sekali untuk memasang APK.

Proyek ini terdiri dari dua bagian:

| Bagian | Isi |
|---|---|
| `mac-host/` | CLI Swift `tabmon-host`: layar virtual, ScreenCaptureKit, encoder H.264 VideoToolbox, server Bonjour/TCP, pengirim UDP |
| `android-app/` | APK Java ringan (60 KB, tanpa library pihak ketiga): discovery, kontrol TCP, penerima UDP, decoder MediaCodec ke SurfaceView |

Untuk saat ini aplikasinya **hanya menampilkan layar**: belum ada input sentuh.

## Cara kerja

```text
Mac                                                         SM-T285
CGVirtualDisplay "TabMon SM-T285" 1280x800@60               NsdManager (Bonjour) / IP manual
  └─ ScreenCaptureKit (NV12, BT.601, kursor ikut)           ControlClient (TCP_NODELAY, PIN HMAC, PING 1 s)
      └─ VideoToolbox H.264 (Constrained Baseline,           UdpVideoReceiver (tanpa jitter buffer)
         low-latency RC, tanpa B-frame, 1 ref frame)           └─ FrameReassembler (nol alokasi per paket)
          └─ UDP 1200 B, DSCP EF  ── Wi-Fi ──►                    └─ MediaCodec HW (OMX.sprd.h264.decoder)
             (TCP bila UDP terblokir)                                 └─ SurfaceView, render frame terbaru saja
```

- Kontrolnya lewat TCP: pairing PIN, konfigurasi, permintaan keyframe, PING/RTT, dan putus bersih. Videonya lewat UDP. Bila UDP tidak sampai ke tablet, tablet otomatis pindah ke TCP setelah 3 detik.
- Paket yang hilang tidak ditunggu. Frame rusak dibuang, tablet meminta keyframe, lalu gambar pulih di keyframe berikutnya.
- Decoder SM-T285 baru mengeluarkan sebuah frame setelah frame berikutnya datang. Karena itu, begitu layar Mac berhenti berubah, host langsung mengirim ulang frame terakhir, sehingga ketikan atau posisi kursor terakhir tidak tertahan di tablet. Bukti ukurnya ada di bagian [Diagnostik](#diagnostik).

### Latensi: target dan hasil ukur

Target awalnya ~25–60 ms *motion-to-photon*. Pengukuran pada 2026-12-24 memakai pola uji sintetis dan transport TCP, karena izin Local Network belum diberikan:

| Tahap | Hasil ukur |
|---|---|
| Encode di Mac (1280x800@60) | ~10–11 ms per frame |
| Decoder tablet, gerakan terus-menerus 60 fps | ~44–49 ms dari antre sampai keluar. Satu frame ditahan sampai frame berikutnya datang, dan decoder bekerja dekat batasnya di 1280x800@60 |
| Decoder tablet, perubahan tunggal di layar diam | ~20–40 ms sesudah frame tiba (sebelum perbaikan: ~106 ms) |
| RTT Wi-Fi 2.4 GHz saat AWDL Mac aktif | 6–118 ms, dengan jeda sesekali sampai ~200 ms |

Decoder SM-T285 sendiri sudah memakan sekitar 45 ms. Jadi latensi total *glass-to-glass* yang
realistis kira-kira **70–110 ms**, tergantung kondisi Wi-Fi. Angka pastinya perlu diukur dengan
uji stopwatch di bagian [Checklist](#checklist-verifikasi-di-sm-t285). Yang paling berpengaruh dari
sisi Anda adalah kebersihan Wi-Fi: lihat [Tuning Wi-Fi](#tuning-wi-fi).

## Kebutuhan

- **Mac:** Apple Silicon, macOS 27, Swift 6 (Xcode atau Command Line Tools).
- **Android SDK** di `~/Library/Android/sdk` (atau `ANDROID_HOME`), berisi:
  - `platforms/android-35`, `build-tools/34.0.0` dan `platform-tools`;
  - `cmdline-tools/latest`, karena D8 9.x di dalamnya dipakai untuk membuat dex;
  - JDK dari Android Studio (JBR), atau `JAVA_HOME`. Tidak perlu Gradle.
- **Tablet:** SM-T285 dengan USB debugging aktif, hanya untuk pemasangan pertama.
- Mac dan tablet berada di **Wi-Fi yang sama**, dan router tidak memakai *AP/client isolation*.

## 1. Jalankan host di Mac

```bash
cd mac-host
swift build -c release
.build/release/tabmon-host
```

Terminal menampilkan IP Mac, port (default `47910`), nama Bonjour `TabMon @ <nama Mac>`, dan
**PIN 6 digit** yang acak setiap start. Pakai `--pin 123456` bila ingin PIN tetap. Untuk berhenti,
tekan Ctrl+C: layar virtual dilepas dan jendela kembali ke layar MacBook. Opsi lengkapnya ada di
`tabmon-host --help`.

### Izin macOS (sekali saja)

1. **Screen Recording** untuk aplikasi terminal yang menjalankan host (Terminal, iTerm, dan sebagainya). Buka System Settings → Privacy & Security → Screen & System Audio Recording, aktifkan aplikasinya, lalu buka ulang terminal.
2. **Local Network (Jaringan Lokal)** untuk aplikasi terminal yang sama, di System Settings → Privacy & Security → Local Network.
   - Tanpa izin ini, macOS memblokir video UDP ke tablet. Log host akan memuat `No route to host` disertai peringatan langkah-langkahnya.
   - Tablet tetap jalan lewat TCP, tetapi TCP lebih mudah tersendat saat Wi-Fi kehilangan paket.
3. **Pilih Extend untuk layar "TabMon SM-T285".** macOS menahan setiap layar baru dalam keadaan mati sampai Anda memilih mode. Ini titik persetujuan macOS dan tidak di-bypass oleh host.
   - Bila macOS menampilkan pilihan untuk layar baru itu, pilih Perluas/Extend.
   - Bila tidak muncul, buka System Settings → Displays, pilih "TabMon SM-T285", lalu jadikan layar yang diperluas.
   - macOS mengingat pilihan ini untuk berikutnya.

## 2. Pasang APK di tablet

```bash
bash android-app/build.sh          # menghasilkan android-app/build/TabMon-SM-T285.apk
adb install -r android-app/build/TabMon-SM-T285.apk
```

APK ditandatangani dengan debug keystore lokal (`~/.android/debug.keystore`, dibuat otomatis bila
belum ada). Setelah terpasang, kabel USB boleh dicabut.

## 3. Menyambung

1. Buka **TabMon** di tablet. Mac yang menjalankan host muncul di daftar "Mac di jaringan ini"; ketuk untuk mengisi IP dan port. Bila router memblokir mDNS, isi IP dan port secara manual.
2. Masukkan **PIN** dari terminal Mac, lalu ketuk **Hubungkan** atau tombol Done di keyboard.
3. Pilihan yang tersedia:
   - transport **UDP** (default, latensi terendah) atau **TCP** (cadangan);
   - **60 fps** (disarankan; lihat [Tuning Wi-Fi](#tuning-wi-fi)) atau 30 fps;
   - bitrate 1,5 / 2,5 / 4 Mbps;
   - decoder (Otomatis = hardware dulu).
4. Saat streaming:
   - ketuk dua kali untuk HUD dan tombol **Putuskan**; tombol Kembali juga memutus sambungan;
   - aplikasi ke latar belakang menghentikan stream, dan kembali ke aplikasi menyambung ulang otomatis.

Pengaturan disimpan di tablet, tetapi **PIN tidak pernah disimpan**: PIN hanya ada di memori selama
aplikasi terbuka.

**Membaca HUD:**

| Bagian | Arti |
|---|---|
| `UDP`/`TCP` | Transport yang sedang dipakai |
| `fps diminta`, `Mbps` | Frame rate yang diminta tablet dan bitrate yang benar-benar diterima |
| `RTT` | Waktu bolak-balik PING ke Mac |
| `decode … ms (tahan N)` | Rata-rata waktu dari frame masuk decoder sampai keluar. N = berapa frame baru masuk selama frame itu ada di decoder (~3,5 normal di SM-T285 pada 60 fps) |
| `tampil` | Frame per detik yang benar-benar dirender |
| `hilang` | Celah paket UDP. Ini Wi-Fi, bukan aplikasi |
| `lewati` | Frame usang yang dilewati demi frame terbaru |
| `input penuh` | Decoder tidak sempat menerima frame. Bila terjadi 3 kali dalam 5 detik, aplikasi otomatis turun ke 30 fps dan memberi tahu |

## Diagnostik

- **`tabmon-host --test-pattern`**: mengirim pola bergerak sintetis.
  - Tidak ada layar virtual, tidak ada rekam layar, dan tidak ada pertanyaan Extend dari macOS.
  - Cocok untuk menguji Wi-Fi, decoder, dan latensi tablet tanpa izin Screen Recording.
  - Izin Local Network tetap perlu untuk UDP.
- **`bash android-app/smoke.sh <ip-mac> [port] [pin] [detik] [udp|tcp] [out.h264]`**: klien uji dari komputer yang memakai kode jaringan aplikasi.
  - Melaporkan waktu autentikasi, fps, bitrate, frame pertama, celah UDP, dan RTT.
  - Tablet yang sedang tersambung membuat klien kedua ditolak BUSY selama 4 detik terakhir masih aktif.
- **`adb logcat -s TabMon`**: baris HUD setiap 5 detik, cocok untuk uji panjang.
- **`bash android-app/tools/decoder-probe.sh`**: mengukur berapa frame yang ditahan decoder tablet.
  - Memakai stream sintetis dari `tabmon-host --selftest-encode`.
  - Hasil di SM-T285: frame N baru keluar setelah frame N+1 masuk, apa pun isi SPS-nya (level, `max_dec_frame_buffering`, POC type 2 sudah dicoba).
- **Unit test:**
  - `cd mac-host && swift test` (43 test);
  - `bash android-app/test.sh` (23 test protokol/reassembler dan 5 test loopback klien).

## Tuning Wi-Fi

SM-T285 hanya mendukung Wi-Fi **2.4 GHz** (802.11 b/g/n). Wi-Fi menyumbang jitter terbesar setelah decoder.

1. **Matikan AWDL di Mac selama memakai TabMon:** `sudo ifconfig awdl0 down`.
   - AWDL melayani AirDrop, Handoff, Universal Control dan Sidecar. Selama aktif, ia berpindah kanal secara berkala dan memicu jeda Wi-Fi puluhan sampai ratusan milidetik.
   - Host menampilkan tip ini bila AWDL aktif.
   - AWDL menyala lagi otomatis saat fitur-fitur itu dipakai atau setelah restart; untuk menyalakannya manual: `sudo ifconfig awdl0 up`.
2. Bila router dual-band, sambungkan **Mac ke 5 GHz** dan tablet ke 2.4 GHz di router yang sama, supaya Mac tidak ikut memakai airtime 2.4 GHz.
3. Di router:
   - pilih kanal 2.4 GHz yang sepi (1, 6, atau 11) dengan lebar 20 MHz;
   - aktifkan **WMM**, karena host menandai video dengan DSCP EF;
   - matikan *AP isolation*.
4. Dekatkan tablet ke router, dan matikan Bluetooth tablet bila tidak dipakai (berbagi radio 2.4 GHz).
5. **Tetap di 60 fps.** Decoder menahan satu frame, jadi di 60 fps tahanan itu 16,7 ms, sedangkan di 30 fps 33 ms. Turunkan bitrate bila `hilang` sering naik.
6. Bila decoder kewalahan (`input penuh` naik, `tampil` < 60), coba resolusi lebih kecil, misalnya `--width 1024 --height 640`. Gambar akan diperbesar ke layar tablet dan sedikit lebih lembut. Opsi ini belum diuji di perangkat.

## Checklist verifikasi di SM-T285

- [ ] **Glass-to-glass:**
  - Untuk pengukuran, pilih sementara **Mirror** untuk layar TabMon, supaya stopwatch milidetik (misalnya di browser) tampil di MacBook dan tablet sekaligus.
  - Foto keduanya bersamaan dengan kamera HP, ≥10 kali. Selisih angkanya adalah latensi; ambil mediannya.
  - Setelah selesai, kembalikan ke Extend.
- [ ] **Ketik di layar yang diam** (misalnya di TextEdit di layar tablet): setiap huruf langsung muncul, tidak menunggu gerakan berikutnya.
- [ ] **Uji 30 menit:** geser jendela dan scroll teks. Pantau `adb logcat -s TabMon` (`tampil`, `hilang`, `input penuh`) dan suhu tablet.
- [ ] **Fallback:**
  - pilih TCP di aplikasi, gambar tetap jalan;
  - tanpa izin Local Network, tablet pindah ke TCP dalam ~3 detik;
  - pilih 30 fps, HUD menunjukkan 30.
- [ ] **Reconnect:**
  - matikan dan nyalakan Wi-Fi tablet, sambungan pulih sendiri (backoff 1/2/4 detik);
  - restart `tabmon-host` dengan `--pin` yang sama, tablet menyambung lagi;
  - Home lalu buka TabMon lagi, stream lanjut.
- [ ] **Ctrl+C di host:** layar virtual hilang dan jendela kembali ke MacBook.

## Keamanan

- PIN 6 digit dibuat acak setiap start. Pairing memakai HMAC-SHA256 dengan nonce 32 byte per koneksi, jadi PIN tidak pernah dikirim lewat jaringan.
- Percobaan PIN dibatasi: 5 kali gagal per IP dalam 60 detik membuat IP itu diblokir 30 detik.
- Datagram video dicocokkan dengan `sessionId` 64-bit dan IP tablet. Paket lain dibuang.
- **Video tidak dienkripsi** (supaya CPU tablet tidak terbebani). Pakai hanya di Wi-Fi pribadi yang tepercaya.
- Hanya satu tablet aktif. Tablet lain ditolak BUSY selama tablet aktif masih berkomunikasi dalam 4 detik terakhir; tablet dengan IP yang sama boleh langsung mengambil alih.
- Log tidak memuat PIN maupun isi layar. Aplikasi tidak menyimpan PIN.

## Batasan yang diketahui

- `CGVirtualDisplay` adalah API privat macOS dan bisa berubah di update besar macOS. Semuanya terisolasi di `VirtualDisplayManager.swift`, sehingga mudah disesuaikan tanpa menyentuh capture, encoder, atau jaringan.
- Pilihan Extend dan izin Screen Recording serta Local Network harus diberikan manusia, sekali saja.
- Decoder SM-T285 menyumbang ~45 ms saat gerakan terus-menerus di 60 fps.
- Belum ada input sentuh.

## Struktur repo

```text
mac-host/      Swift package: TabMonCore (protokol, Annex-B, rewrite SPS), TabMonHost (CLI),
               TabMonVirtualDisplay (shim Obj-C CGVirtualDisplay), Tests/
android-app/   AndroidManifest.xml, res/, src/main (aplikasi), src/test (unit test, smoke client),
               tools/ (probe decoder, generator ikon), build.sh, test.sh, smoke.sh
docs/          Spesifikasi desain dan rencana implementasi
```
