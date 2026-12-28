# TabMon: SM-T285 sebagai layar kedua MacBook lewat Wi-Fi

[![CI](https://github.com/mluthfij/SecondMonitorSM-T285/actions/workflows/ci.yml/badge.svg)](https://github.com/mluthfij/SecondMonitorSM-T285/actions/workflows/ci.yml)
[![Rilis](https://img.shields.io/github/v/release/mluthfij/SecondMonitorSM-T285)](https://github.com/mluthfij/SecondMonitorSM-T285/releases/latest)

TabMon menjadikan Samsung Galaxy Tab A 7.0 (SM-T285, LineageOS 14.1 / Android 7.1.2) sebagai
**layar kedua (extended display)** untuk MacBook Pro M1 Pro, sepenuhnya lewat Wi-Fi. Kabel USB
hanya dipakai sekali untuk memasang APK.

Proyek ini terdiri dari dua bagian:

| Bagian | Isi |
|---|---|
| `mac-host/` | Aplikasi menu bar macOS `TabMon.app` (tanpa jendela Terminal) + CLI Swift `tabmon-host`: layar virtual, ScreenCaptureKit, encoder H.264 VideoToolbox, server Bonjour/TCP, pengirim UDP |
| `android-app/` | APK Java ringan (~324 KB, hanya menyertakan `zxing-core-3.5.4.jar` offline untuk scan QR — tanpa Google Play Services): discovery, kontrol TCP/WSS (RFC 6455), penerima UDP, decoder MediaCodec ke SurfaceView, audio IMA-ADPCM (`AudioTrack`), pengenal gerakan sentuh & zoom cubit lokal, pemindai QR kamera belakang, tombol cepat Kabel USB, host tersimpan & mode Remote/Tunnel |

Layar sentuh tablet juga bisa **mengontrol Mac**: ketuk untuk klik, geser untuk drag, tahan untuk
klik kanan, dan dua jari untuk scroll. Lihat [Kontrol sentuh](#kontrol-sentuh).

## Unduh

Ambil versi terbaru di halaman [Releases](https://github.com/mluthfij/SecondMonitorSM-T285/releases/latest):

| File | Untuk |
|---|---|
| `TabMon-macOS-<versi>.zip` | Mac Apple Silicon, macOS 14 ke atas: aplikasi menu bar `TabMon.app` |
| `TabMon-Android-<versi>.apk` | Tablet (dibuat untuk SM-T285, Android 6.0 ke atas) |
| `tabmon-inputd` | Opsional, tablet ber-root: lihat [Mouse & keyboard Bluetooth](#mouse--keyboard-bluetooth-dipasangkan-ke-tablet) |
| `SHA256SUMS.txt` | Checksum unduhan |

- **Mac:** ekstrak zip dan pindahkan `TabMon.app` ke Applications. Aplikasinya belum dinotarisasi Apple,
  jadi saat pertama dibuka macOS menolaknya. Buka System Settings → Privacy & Security, lalu klik
  **Open Anyway**. Izin macOS (lihat [Izin macOS](#izin-macos-sekali-saja)) perlu diberikan lagi setiap
  kali memasang versi baru, karena build rilis belum ditandatangani dengan Developer ID.
- **Tablet:** `adb install -r TabMon-Android-<versi>.apk`, atau buka file APK-nya di tablet. APK rilis
  ditandatangani dengan kunci rilis TabMon. Kalau tablet masih memakai APK hasil build sendiri, hapus
  aplikasi itu dulu, karena tanda tangannya berbeda.
- Untuk membangun sendiri dari kode, ikuti langkah 1 dan 2 di bawah.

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
- Saat Space di layar laptop bergeser (swipe 3 jari atau Ctrl+←/→), ScreenCaptureKit kadang menggambar jendela laptop yang lewat sebagai blok hitam di layar TabMon. Sisa blok itu bahkan bisa tertinggal beberapa detik sesudahnya. Host mengenali pergeseran itu dari daftar jendela macOS. Selama Space bergeser, frame ditahan dan tablet tetap menampilkan gambar bersih terakhir. Sesudahnya, ScreenCaptureKit dipaksa menggambar ulang seluruh layar.
- Sentuhan dikenali di tablet, lalu dikirim lewat koneksi TCP yang sama sebagai perintah mouse dan scroll (posisi relatif terhadap layar). Host mengubahnya menjadi event mouse macOS di layar "TabMon SM-T285".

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

### Cara utama: aplikasi menu bar `TabMon.app` (tanpa Terminal)

```bash
bash mac-host/build-app.sh
cp -R mac-host/build/TabMon.app /Applications/   # opsional
open mac-host/build/TabMon.app                   # atau buka TabMon dari Applications/Spotlight
```

- Ikon **TabMon** muncul di menu bar kanan atas (tanpa ikon Dock dan tanpa jendela Terminal).
- Klik ikon → nyalakan switch **TabMon** untuk mengaktifkan host, lihat/salin **PIN 6 digit** dan alamat Mac, klik ikon **QR** di sebelah PIN untuk menampilkan kode QR pairing (`LAN`, `VPN`, atau `WSS` sesuai transport aktif), atur kontrol sentuh / HiDPI / mulai otomatis, atau buka jendela **Log** bila perlu.
- Gunakan **PIN kustom…** jika ingin PIN tetap sementara (hanya disimpan di memori, tidak ditulis ke disk).
- Skrip `build-app.sh` otomatis memakai sertifikat **Apple Development** lokal jika tersedia (agar macOS mengingat izin Screen Recording, Local Network, dan Accessibility saat build ulang).

### Alternatif: CLI `tabmon-host` di Terminal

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
3. **Cara memakai layar "TabMon SM-T285".** macOS menahan setiap layar baru dalam keadaan mati sampai mode dipilih.
   - **Default: mirror otomatis.** Begitu tablet tersambung, host langsung menjadikan tablet salinan layar Mac (resolusi Mac tidak diubah), tanpa menunggu pilihan di Control Center. Switch **Mirror layar Mac saat tersambung** di menu TabMon (aktif secara default; CLI: `--mirror`) mengaturnya. Extend tetap bisa dipilih kapan saja lewat Control Center → Screen Mirroring atau System Settings → Displays. Kalau macOS menolak mirror otomatis dalam 20 detik, host kembali menunggu pilihan seperti di bawah.
   - Dengan switch itu mati, macOS menanyakan modenya seperti biasa:
   - **Extend / Perluas:** tablet menjadi layar tambahan dengan desktopnya sendiri. Ini cara pakai yang biasa.
   - **Share entire screen (mirror):** tablet menampilkan salinan seluruh layar Mac. Mac tetap di resolusinya sendiri. Karena bentuk layarnya berbeda, gambar Mac diregang sedikit supaya memenuhi tablet tanpa bar hitam: layar 1512×982 tampil sekitar 4% lebih lebar.
     - macOS sendiri menjadikan tablet sebagai sumber mirror, sehingga Mac turun ke 1280×800.
     - Host membalik mirror itu sekitar 2 detik setelah dipilih, supaya tablet yang mengikuti Mac.
   - Bila pilihan tidak muncul, buka System Settings → Displays, pilih "TabMon SM-T285", lalu pilih cara memakainya di sana.
   - macOS memberi layar virtual identitas baru setiap kali host dijalankan, jadi pertanyaan ini muncul lagi setiap start.
4. **Accessibility**, untuk kontrol sentuh, juga untuk aplikasi terminal yang sama: System Settings → Privacy & Security → Accessibility.
   - Saat tablet yang meminta kontrol sentuh pertama kali tersambung, macOS menampilkan permintaan izin ini sendiri.
   - Host memeriksa izin setiap detik, jadi sentuhan biasanya langsung aktif setelah diizinkan, tanpa sambung ulang. Bila belum aktif, jalankan ulang host.
   - Tanpa izin ini, tablet tetap menampilkan layar, dan HUD menunjukkan `sentuh: menunggu izin Accessibility di Mac`.
   - Tidak perlu kontrol sentuh? Jalankan host dengan `--no-input`, maka izin ini tidak diminta.

## 2. Pasang APK di tablet

```bash
bash android-app/build.sh          # menghasilkan android-app/build/TabMon-SM-T285.apk
adb install -r android-app/build/TabMon-SM-T285.apk
```

APK ditandatangani dengan debug keystore lokal (`~/.android/debug.keystore`, dibuat otomatis bila
belum ada). Dependency pemindai QR offline di-pin di `android-app/libs/zxing-core-3.5.4.jar`
(Maven Central, SHA-256 `71de5d89341b5fcf5dd89da7f44e84d825d0e084cdf3ec77c9abe26b0f0ceb13`).
Setelah terpasang, kabel USB boleh dicabut.

## 3. Menyambung

1. Buka **TabMon** di tablet. Cara tercepat: klik ikon **QR** di popover `TabMon.app` Mac (pilih tab `LAN`, `VPN`, atau `WSS` bila tersedia), lalu ketuk **Scan QR** di tablet dan izinkan akses **Kamera** (sekali saja). Mode, alamat, port, preset, dan kunci langsung terisi lalu tersambung otomatis.
   - Cara manual: Mac yang menjalankan host muncul di daftar "Mac di jaringan ini"; ketuk untuk mengisi IP dan port. Bila router memblokir mDNS, isi IP dan port secara manual.
2. Untuk sambung manual, masukkan **PIN** (atau passphrase tunnel/remote) dari Mac, lalu ketuk **Hubungkan** atau tombol Done di keyboard.
3. Pilihan yang tersedia:
   - transport **UDP** (default, latensi terendah) atau **TCP** (cadangan);
   - **15 / 30 / 60 fps** (disarankan 60 fps di LAN; 15–30 fps di mode Remote/WAN);
   - bitrate **0,5 / 1 / 1,5 / 2,5 / 4 Mbps**;
   - **Mode Remote (VPN / lintas jaringan)** — timeout lebih longgar (12 dtk), preset 30 fps / 1 Mbps / TCP / audio mati, dan mendukung passphrase 12–128 karakter;
   - **Host tersimpan** — ketuk **Simpan host ini** untuk menyimpan label + IP/hostname + port (PIN/passphrase tidak pernah disimpan); tekan lama baris untuk menghapus;
   - decoder (Otomatis = hardware dulu);
   - **Sentuh layar mengontrol Mac** (default aktif).
   - **Putar audio Mac di tablet** (default mati; juga bisa dinyalakan/dimatikan live dari tombol **Audio: Aktif / Mati** di HUD 3 jari).
4. Saat streaming:
   - HUD dan tombol **Putuskan** muncul dengan **ketuk tiga jari** bila sentuh aktif, atau **ketuk dua kali** bila sentuh mati;
   - tombol Kembali juga memutus sambungan;
   - TabMon ke latar belakang (Home, pindah aplikasi, layar mati) **tidak memutus sesi**: Mac berhenti
     mengirim video dan audio, sambungan tetap login, dan layar virtual di Mac tetap ada. Saat TabMon dibuka
     lagi, layar Mac langsung tampil tanpa verifikasi PIN atau sambung ulang;
   - selama itu notifikasi **Tersambung ke …** tampil: ketuk untuk kembali, atau **Putuskan** untuk memutus
     (Android 13+ menampilkannya hanya bila notifikasi TabMon diizinkan di Setelan; sesi tetap jalan tanpa itu);
   - sesi berakhir bila TabMon **ditutup dari Recents** (geser kartunya), lewat **Putuskan**, atau tombol Kembali.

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
| `sentuh` | `aktif`; `menunggu izin Accessibility di Mac`; `mode uji` (host `--test-pattern`: sentuhan hanya dicatat di log host); `tidak didukung host` (host versi lama atau `--no-input`); `mati` (dimatikan di tablet) |
| `audio` | `aktif` (IMA-ADPCM 48 kHz stereo); `mati` (dimatikan di tablet); `tidak didukung host` (host lama, `--test-pattern`, atau layanan *Suara Mac ke tablet* dimatikan di Mac) |
| `mic` | `aktif` (mic tablet terkirim ke TabMon Mic); `menunggu`; `izin ditolak`; `tidak bisa dibuka`; `mati` (Mac tidak meminta mic) |

### Perangkat tersimpan (tanpa PIN berikutnya)

- Setelah tablet masuk **sekali** dengan PIN (ketik atau scan QR), Mac dan tablet sama-sama menyimpan pairing. Berikutnya tablet tersambung **tanpa PIN**, dan saat aplikasi dibuka langsung tersambung otomatis ke Mac terakhir (centang *Sambung otomatis…* di bagian **Mac terpasang**).
- Mac: bagian **PERANGKAT TERSIMPAN** di menu TabMon menampilkan tiap tablet: Online/Offline, koneksi saat ini atau terakhir (mis. `USB · TCP`, `LAN · UDP`, `VPN`, `WSS`), tanggal disimpan, ganti nama (ikon pensil), dan **Hapus** (sesi yang berjalan ikut diputus). Switch *Simpan otomatis perangkat baru* mengatur apakah PIN yang benar langsung menyimpan tablet. Data ada di `~/Library/Application Support/TabMon/paired-devices.json` (izin 0600, maks. 8 perangkat, dipakai bersama oleh `TabMon.app` dan CLI).
- Tablet: bagian **Mac terpasang** menampilkan tiap Mac dengan jenis koneksi terakhir, tombol **Sambung**, dan **Hapus**. Bila Mac sudah menghapus tablet, pairing di tablet ikut terhapus dan tablet meminta PIN lagi.
- **IP Mac berubah (DHCP) tidak masalah:** Mac mengumumkan ID pairing-nya di Bonjour (TXT `id`). **Sambung** (dan sambung otomatis) untuk Mac yang terakhir lewat LAN mencari Mac itu dulu, hingga 3 detik, lalu menyambung ke alamatnya yang sekarang. Kalau belum terlihat, tablet mencoba alamat tersimpan; begitu Mac muncul di alamat lain (misalnya TabMon di Mac baru dinyalakan), tablet pindah sendiri. Hal yang sama berlaku saat koneksi putus dan Mac kembali di alamat baru. Mac lewat USB, VPN, dan WSS langsung memakai alamat tersimpan. Host lama tanpa `id` dicocokkan lewat nama Bonjour.
- Agar tablet bisa langsung tersambung setelah TabMon di Mac dibuka ulang, nyalakan **Mulai otomatis** di menu TabMon. Tanpa itu, host baru berjalan setelah switch utama dinyalakan.
- Keamanan: kunci perangkat diturunkan di kedua sisi dari PIN + nonce handshake (HMAC-SHA256), jadi tidak ada rahasia baru yang dikirim lewat jaringan. Kekuatannya sama dengan PIN/passphrase saat pairing. Tablet/host versi lama tetap memakai PIN seperti biasa.

### Layanan: layar, sentuhan, suara, dan mic tablet

Bagian **LAYANAN** di menu TabMon menampilkan setiap layanan beserta syaratnya sebagai chip: hijau ✓ berarti siap, oranye berarti perlu tindakan (klik chip untuk membuka pengaturan yang tepat atau memasang driver).

| Layanan | Switch | Syarat |
|---|---|---|
| **Layar kedua** | switch utama di atas | Screen Recording (+ Local Network bila diblokir) |
| **Kontrol sentuh & keyboard** | ya (ubah saat host mati) | Accessibility |
| **Suara Mac ke tablet** | ya, live | Screen Recording. Tablet tetap memakai tombol **Audio** miliknya; switch ini hanya mengizinkan atau melarang. |
| **Mic tablet ke Mac** | ya, live | Driver **TabMon Mic** (dipasang sekali; macOS meminta password admin) + izin mikrofon di tablet |
| **Kamera tablet ke Mac** | ya, live | Izin kamera di tablet. Tampil di jendela **Kamera Tablet**, dan sebagai webcam **TabMon Camera**: di semua aplikasi bila TabMon ditandatangani tim Apple Developer berbayar, atau lewat plug-in DAL (satu langkah di Recovery) hanya di aplikasi yang menerima plug-in, seperti Zen dan CapCut (bukan Discord desktop) |
| **Clipboard tablet ke Mac** | ya, live (default nyala) | Tidak ada izin tambahan. Teks yang disalin di tablet bisa ditempel di Mac dengan ⌘V. Butuh aplikasi TabMon baru di tablet dan di Mac |

**Mic tablet ke Mac:**
- Nyalakan switch **Mic tablet ke Mac**. Bila driver belum ada, TabMon memasangnya ke `/Library/Audio/Plug-Ins/HAL/TabMonMic.driver` dan memulai ulang Core Audio (suara Mac hilang sesaat).
- Di Zoom, Meet, Discord, QuickTime, dan aplikasi lain, pilih mikrofon **TabMon Mic**. Driver ini juga punya perangkat "TabMon Mic Feed" yang disembunyikan, tempat TabMon memutar suara tablet. Perangkat itu tidak muncul di daftar output.
- Saat tablet tersambung, Mac meminta mic tablet. Pertama kali, Android menanyakan izin mikrofon. Suara dikirim 16 kHz mono IMA-ADPCM (~70 kbps) lewat kanal kontrol, sehingga jalan sama baiknya lewat LAN, USB, VPN, dan Cloudflare (WSS).
- Chip **Mic tablet aktif** menandakan suara sedang masuk. **Izinkan mikrofon di tablet** berarti izin di tablet ditolak: aktifkan di Settings → Apps → TabMon → Permissions, lalu sambung ulang.
- Tablet memakai sumber suara panggilan (dengan echo canceller bila perangkat punya). Bila suara Mac juga diputar di speaker tablet, gema tetap mungkin terdengar; pakai earphone atau matikan **Suara Mac ke tablet** saat menelepon.
- CLI: `tabmon-host --mic` (driver harus sudah terpasang). Menghapus driver: `sudo rm -rf /Library/Audio/Plug-Ins/HAL/TabMonMic.driver && sudo killall coreaudiod`.

**Kamera tablet ke Mac:**
- Nyalakan switch **Kamera tablet ke Mac**. Pertama kali, Android menanyakan izin kamera. Switch itu satu-satunya tombol nyala/mati kamera.
- Chip **Kamera depan · ganti** berpindah ke kamera belakang dan kembali. Kamera depan ditampilkan seperti cermin.
- Jendela **Kamera Tablet** menampilkan gambar live:
  - Bila TabMon Camera bisa dipakai aplikasi lain (plug-in DAL diizinkan atau Camera Extension terpasang), jendela itu hanya pratinjau seperti pada webcam. Ia tidak muncul sendiri; buka lewat chip **Kamera tablet aktif · lihat** di popover. Menutupnya tidak mematikan kamera.
  - Tanpa TabMon Camera, jendela itu satu-satunya tempat kamera tampil. Ia muncul sendiri saat kamera aktif, dan menutupnya mematikan switch.
  - Bila tablet terputus, jendela disembunyikan.
- Tablet mengirim H.264 1280×720 hingga 30 fps (~2,5 Mbps) lewat kanal kontrol, jadi jalan lewat LAN, USB, VPN, dan Cloudflare (WSS). Bila jaringan tersendat, tablet membuang frame dan mulai lagi dari keyframe.
- **TabMon Camera** adalah kamera sistem milik TabMon (Camera Extension di `mac-host/CameraExtension/`). Kamera ini muncul di Discord, Zoom, Meet, FaceTime, dan semua aplikasi Mac lain. Selama tablet belum mengirim gambar, kamera ini menampilkan layar petunjuk.
- Pemasangan TabMon Camera:
  1. Apple ID di Xcode harus anggota **Apple Developer Program** berbayar. Masuk di Xcode → Settings → Accounts.
  2. Jalankan `mac-host/build-app.sh`. Script memakai tim berbayar pertama yang dikenal Xcode (atau `TABMON_TEAM=<team id>`), lalu Xcode membuat profil penandatanganannya. Langkah `[3c/4]` harus menulis `disertakan`.
  3. Salin `mac-host/build/TabMon.app` ke `/Applications` dan buka dari sana. macOS hanya memasang ekstensi dari folder itu.
  4. Nyalakan **Kamera tablet ke Mac**. Saat chip menulis **Izinkan TabMon Camera di System Settings**, klik chip itu, lalu aktifkan TabMon Camera di General → Login Items & Extensions → Camera Extensions.
  5. Di Discord (Settings → Voice & Video → Camera) atau aplikasi lain, pilih **TabMon Camera**.
- Hanya TabMon (signing ID `com.tabmon.host`) yang boleh mengirim gambar ke TabMon Camera; aplikasi lain ditolak.
- **Tanpa akun berbayar: plug-in DAL.** `build-app.sh` juga membangun `TabMonCamera.plugin` (`mac-host/Drivers/TabMonCamera/`), plug-in kamera gaya lama yang tidak perlu ditandatangani tim berbayar. Saat switch kamera dinyalakan, TabMon memasangnya ke `/Library/CoreMediaIO/Plug-Ins/DAL` lewat prompt admin.
  - macOS memuat plug-in pihak ketiga hanya setelah satu override diubah dari Recovery (sekali saja, SIP tetap aktif). Chip **TabMon Camera: izinkan sekali di Recovery (klik)** di popover menampilkan langkah ini dan bisa menyalin perintahnya:
    1. Matikan Mac. Tahan tombol power sampai muncul "Loading startup options", pilih Options → Continue.
    2. Bila diminta, pilih akun admin dan masukkan password-nya.
    3. Buka Utilities → Terminal, jalankan `system-override legacy-camera-plugins-without-sw-camera-indication=on`, lalu `reboot`.
    4. Cek dari macOS: `system-override legacy-camera-plugins-without-sw-camera-indication` harus menulis `= on`.
  - Setelah itu buka ulang aplikasinya, lalu pilih **TabMon Camera**.
  - Plug-in hanya dimuat oleh aplikasi yang menerima kode tim lain (`disable-library-validation`). Dicek di Mac ini pada 2026-12-28 (tanda tangan aplikasi, dan proses uji bertanda tangan tim lain yang tidak melihat TabMon Camera):
    - Bisa: browser berbasis Firefox (Zen), CapCut, Microsoft Outlook dan PowerPoint (sandbox tanpa library validation; proses uji serupa melihat TabMon Camera).
      - Zen: plug-in termuat di proses utamanya, tempat Firefox membaca kamera. Proses konten (`plugin-container`) tidak menyentuh kamera. Dicek dengan salinan Zen yang dijalankan tanpa jendela (`--headless`) dan halaman yang memanggil `enumerateDevices()`.
      - Discord versi web (discord.com/app) di Zen belum diuji, karena butuh akun Discord.
    - **Discord desktop tidak bisa.** Daftar kamera panggilannya dibuat di proses renderer (yang memuat `discord_voice.node`), dan proses itu memakai library validation. Plug-in memang termuat di proses VideoCaptureService Discord, tetapi menu kamera panggilan tidak memakai proses itu.
    - Tidak bisa: Chrome (semua helper-nya memakai library validation), Safari, aplikasi Zoom, Microsoft Teams, WhatsApp, Telegram, FaceTime, Photo Booth, QuickTime.
    - Untuk aplikasi itu, bagikan jendela **Kamera Tablet** sebagai berbagi layar, atau pakai Camera Extension di atas (satu-satunya cara untuk semua aplikasi).
  - Konsekuensi override: indikator kamera di menu bar tidak menyala saat TabMon Camera dipakai.
  - TabMon menulis frame 1280×720 BGRA ke `/tmp/com.tabmon.camera.<uid>` (mode 0600), dan plug-in di dalam aplikasi pemakainya membacanya pada 30 fps. Tanpa frame baru, kamera menampilkan layar gelap.
  - Memeriksa plug-in termuat: `log show --last 10m --predicate 'subsystem == "com.tabmon.camera.dal"'` menulis `TabMon Camera loaded in …`, lalu `started in …` saat aplikasi menyalakan kamera.
  - Menghapus: `sudo rm -rf /Library/CoreMediaIO/Plug-Ins/DAL/TabMonCamera.plugin`.
- **Izinkan kamera di tablet** berarti izinnya ditolak: aktifkan di Settings → Apps → TabMon → Permissions, lalu sambung ulang. **Kamera tablet tidak bisa dibuka** biasanya berarti aplikasi lain di tablet sedang memakai kamera.
- Tablet dengan aplikasi TabMon lama tidak mengumumkan kamera, sehingga Mac tidak memintanya.

**Clipboard tablet ke Mac:**
- Teks yang disalin di tablet masuk ke clipboard Mac, lalu tempel di Mac dengan ⌘V (dari keyboard Mac, baris tombol Mac di tablet, atau keyboard Bluetooth). Hanya arah tablet → Mac, dan hanya teks (bukan gambar atau file), maksimal 64 KB.
- Switch **Clipboard tablet ke Mac** di menu TabMon menyala secara default. Mematikannya langsung menghentikan kiriman dari tablet. CLI: `tabmon-host --no-clipboard`.
- Kapan teks dikirim:
  - **Otomatis.** Di Android 10 ke atas, aplikasi hanya boleh membaca clipboard saat sedang di depan. Jadi teks yang disalin di aplikasi lain (misalnya Chrome di tablet) dikirim begitu TabMon dibuka lagi. Salinan di dalam TabMon sendiri, misalnya **Salin layar** di terminal, langsung terkirim. Di Android 7–9, setiap salinan langsung terkirim, juga saat TabMon di belakang.
  - **Salin ke Mac.** Pilih teks di aplikasi (Chrome dan sebagian besar aplikasi lain), lalu pilih **Salin ke Mac** di menu teks (bila tidak terlihat, ada di ⋮), atau bagikan teks lewat **Bagikan → Salin ke Mac**. Cara ini tidak membuka TabMon dan selalu mengirim, juga teks yang sama dengan sebelumnya. Bila tidak terkirim, toast menjelaskan sebabnya (belum tersambung, switch di Mac mati, TabMon di Mac versi lama, atau teks terlalu panjang).
- Toast **Disalin ke Mac** muncul di tablet setiap kali teks masuk ke clipboard Mac. Android 12 ke atas juga bisa menampilkan pemberitahuan singkat dari sistem bahwa TabMon membaca clipboard, setiap kali TabMon mengambil teks yang baru disalin. Itu normal.
- Saat menyambung, isi clipboard yang sudah ada di tablet tidak dikirim, jadi clipboard Mac tidak tertimpa salinan lama. Teks yang sama juga tidak dikirim dua kali secara otomatis.
- Chip di menu TabMon menulis **Terakhir HH:mm · N karakter** setelah teks masuk. **Perbarui aplikasi TabMon di tablet** berarti aplikasi di tablet belum mendukung clipboard. Log host hanya mencatat jumlah karakter, tidak pernah isinya.

## Kontrol sentuh

| Gerakan di tablet | Mode Trackpad (default) | Mode Sentuh |
|---|---|---|
| Geser 1 jari | Gerakkan kursor secara **relatif** dari mana saja (kursor tidak lompat ke titik sentuh; bisa lintas ke layar MacBook juga) | Drag tombol kiri langsung di titik sentuh |
| Ketuk 1 jari | Klik kiri di posisi kursor saat ini | Klik kiri di titik sentuh |
| Ketuk dua kali | Klik ganda di posisi kursor saat ini | Klik ganda di titik sentuh |
| Ketuk lalu segera geser (tap-drag) | Drag tombol kiri dari posisi kursor saat ini | — (gunakan geser 1 jari langsung) |
| Tahan diam (~0,5 dtk) / ketuk 2 jari | Klik kanan di posisi kursor saat ini | Klik kanan di titik sentuh / tengah jari |
| Geser 2 jari | Scroll di posisi kursor saat ini (tanpa memindahkan kursor) | Scroll di bawah kedua jari |
| Cubit 2 jari | **Zoom lokal** layar tablet (`1,0×–4,0×`) & geser area (*pan*) tanpa mengganggu Mac; bisa dimatikan di panel sambung / HUD | Sama |
| Geser 3 jari atas / bawah | **Mission Control** / **App Exposé**, terbuka mengikuti jari | Sama |
| Geser 3 jari kiri / kanan | Pindah Space kanan / kiri, Space bergeser bersama jari | Sama |
| Ketuk 3 jari | Tampilkan/sembunyikan HUD & tombol ganti **Mode: Trackpad / Sentuh** | Sama |

- Kursor Mac melompat ke titik yang disentuh. Klik baru dikirim saat jari diangkat, dan drag baru dimulai setelah jari bergeser beberapa piksel. Karena itu, jari kedua yang menyusul tidak pernah meninggalkan klik nyasar.
- Posisi sentuhan dipetakan ke layar "TabMon SM-T285".
  - Dalam mode mirror (Share entire screen), seluruh tablet mewakili seluruh layar Mac, jadi sentuhan mendarat di titik yang terlihat.
- Sampel sentuhan dikirim begitu datang dari panel sentuh, tanpa menunggu frame layar berikutnya.
- **Swipe 3 jari mengikuti jari (macOS 27):** seperti di trackpad Mac, Space dan Mission Control bergerak bersama jari, bukan melompat sekali. Arahnya terkunci di awal (mendatar atau tegak). Saat jari diangkat, swipe **jadi** kalau sudah digeser ≥ 30% lebar/tinggi layar atau di-*flick* ke arah itu, dan **kembali** kalau dilepas di tengah atau ditarik balik. Swipe berlaku untuk layar TabMon, karena kursor dibawa ke sana di awal swipe. Host di macOS lama, atau host versi lama, tetap memakai cara sebelumnya: `Ctrl+↑/↓/←/→` sekali per swipe. Event *dock swipe* yang dipakai tidak didokumentasikan Apple, jadi bisa berubah di versi macOS berikutnya.
- Belum didukung: klik tengah.
- **Zoom lokal (`1,0×–4,0×`):** aktif/mati lewat checkbox **Aktifkan zoom cubit (di layar tablet)** di panel sambung atau baris ke-2 HUD 3 jari (**`Zoom: Aktif / Mati`**, **`−`**, **`1,0×`** untuk reset, **`+`**). Mematikan zoom otomatis mengembalikan layar ke `1,0×`. (Catatan: gestur cubit berjalan saat kontrol sentuh aktif; tombol `−` / `1,0×` / `+` di HUD tetap bisa dipakai.)
- **Keyboard virtual (khusus layar tablet):** aktifkan/matikan lewat tombol **Keyboard: Aktif / Mati** di HUD (ketuk 3 jari) atau centang di panel sambung. Saat aktif, **mengklik kolom input teks di Mac** (melalui deteksi *Accessibility* tanpa membaca isi teks) **otomatis memunculkan** *compose bar* + keyboard di tablet — tersedia juga tombol **`⌨`** di pojok kanan bawah untuk membukanya manual. Ketik di kotak pratinjau di atas keyboard → ketuk **Kirim** untuk mengetik teks ke kolom aktif di Mac (tersedia juga tombol `⌫` dan `↵`). Teks langsung dikosongkan setelah dikirim atau saat ditutup.
- **Tombol Mac di atas keyboard virtual:** baris `⌃ ⌥ ⇧ ⌘ · esc tab · ← ↑ ↓ → · ⌘C ⌘V ⌘Z ⌘A · Ketik langsung` muncul di atas kotak ketik (butuh host yang menerima tombol keyboard fisik; di host lama baris ini disembunyikan).
  - **⌃ ⌥ ⇧ ⌘ menempel:** ketuk sekali (biru) untuk satu tombol berikutnya, ketuk lagi (biru tua, bergaris bawah) untuk mengunci, dan ketuk ketiga kalinya untuk melepas. Contoh: ⌘ lalu huruf `c` di keyboard tablet = ⌘C di Mac, ⌘ ⇧ lalu `z` = ⌘⇧Z, ⌥ lalu ← = lompat satu kata. Huruf dikirim sebagai tombol layout ABC (US) Mac.
  - **esc, tab, panah,** dan tombol pintas **⌘C ⌘V ⌘Z ⌘A** dikirim sebagai tombol sungguhan, jadi ikut digabung dengan pengubah yang sedang aktif (⇧ lalu → memilih teks). ⌫ dan ↵ di kotak ketik juga begitu.
  - **Ketik langsung** (hijau saat aktif, diingat): setiap huruf langsung masuk ke Mac tanpa **Kirim**, dan ⌫ di keyboard tablet menghapus di Mac. Cocok untuk Terminal, kolom pencarian, dan aplikasi tanpa kolom teks. Saran ketik dan koreksi otomatis keyboard tablet dimatikan selama mode ini.
- **Melihat layar di balik keyboard:** selama keyboard terbuka, **geser dua jari** ke atas untuk menaikkan gambar Mac sampai bagian yang tertutup keyboard terlihat, dan ke bawah untuk menurunkannya lagi. Setelah gambar mentok, sisa geseran menggulir Mac seperti biasa. Di mode Sentuh, titik yang terakhir diketuk (misalnya kolom teks di bagian bawah layar) otomatis dinaikkan ke atas keyboard saat keyboard muncul. Ketukan tetap mendarat tepat di bagian gambar yang disentuh, dan gambar kembali ke posisi semula saat keyboard ditutup.
- Mematikan kontrol sentuh: hapus centang **Sentuh layar mengontrol Mac** di tablet, atau jalankan host dengan `--no-input`.

### Kunci Mac (keyboard dan trackpad Mac dikunci, tablet tetap mengontrol)

Selama tablet mengontrol Mac, keyboard, trackpad, mouse dan tombol media Mac bisa dikunci,
supaya sentuhan tak sengaja di MacBook tidak mengganggu.

- **Mengunci dari tablet:** ketuk 3 jari, lalu **Kunci Mac**. Lencana oranye **🔒 Mac terkunci** muncul di kanan atas layar.
  Ketuk lencana itu (atau **Buka Kunci Mac** di HUD) untuk membuka.
- **Membuka dari Mac:** tekan **Ctrl+C** di keyboard Mac, atau **klik trackpad 5x cepat** (dalam 2 detik).
  Ctrl+C yang dikirim dari tablet tetap jadi copy biasa dan tidak membuka kunci.
- **Membuka dari menu bar:** baris **Kunci** di popover TabMon punya tombol **Buka** (bisa diklik dari tablet). Ikon menu bar berubah jadi gembok oranye selama terkunci.
- Tombol kunci hanya muncul bila sentuhan tablet benar-benar mengontrol Mac (izin Accessibility aktif). Kalau tidak, tidak ada yang bisa mengontrol Mac saat terkunci.

Kunci terbuka otomatis bila:

| Kejadian | Kapan |
|---|---|
| Tablet putus (Wi-Fi mati, tablet sleep, aplikasi ditutup) | Langsung, atau ±4 detik setelah heartbeat berhenti (diuji 2026-12-24) |
| Tablet lain tersambung, host dimatikan, atau sentuhan tidak lagi mengontrol Mac | Langsung |
| TabMon crash, di-quit, atau Mac restart | Langsung. Status kunci hanya ada di memori dan tidak pernah disimpan |
| macOS mematikan event tap dan gagal dinyalakan lagi, atau izin Accessibility dicabut | ≤ 1 detik (watchdog) |

Batasan:

- **Secure Input** (kolom password, *Secure Keyboard Entry* di Terminal): selama aktif, keyboard Mac **tidak** terkunci dan Ctrl+C tidak terbaca. Trackpad tetap terkunci. Tablet dan menu bar menampilkan peringatan; buka dengan 5 klik cepat atau dari tablet.
- Tombol power/Touch ID, menutup lid, dan layar login macOS tidak bisa diblokir. Fitur ini mencegah sentuhan tak sengaja, bukan pengganti lock screen.
- Uji dulu di Mac Anda tanpa tablet: `swift run -c release tabmon-host --lock-test` (dari Terminal yang sudah punya izin Accessibility). Mac terkunci maksimal 30 detik, kursor bergeser sendiri tiap detik sebagai pengganti tablet, dan Ctrl+C atau 5 klik membuka kunci. Di akhir, ringkasan jumlah event yang diblokir dicetak (isi ketikan tidak pernah dibaca).

### Mouse & keyboard Bluetooth (dipasangkan ke tablet)

Mouse dan keyboard Bluetooth bisa dipasangkan langsung ke tablet. Selama streaming, perangkat itu
mengontrol Mac di layar TabMon, sama seperti sentuhan.

- **Memasangkan:** di panel sambung, ketuk **Mouse & keyboard Bluetooth…**. Layar ini menampilkan perangkat yang sudah terpasang beserta statusnya (**Tersambung / Tidak tersambung**), dengan tombol **Hubungkan**, **Putuskan** dan **Lupakan**. Untuk perangkat baru: nyalakan mode pairing di mouse/keyboard, ketuk **Cari perangkat**, lalu **Pasangkan**. Bila keyboard meminta kode, ketik kode yang muncul lalu tekan Enter. Setelah terpasang, TabMon langsung menyambungkan profil HID-nya.
- Android 7 hanya memberi hasil pencarian Bluetooth ke aplikasi yang punya izin **Lokasi**. TabMon memintanya saat pertama kali mencari, tetapi tidak membaca lokasi. Android 12+ meminta izin **Perangkat sekitar**.
- Secara default daftar hanya menampilkan keyboard, mouse, dan perangkat tanpa jenis yang punya nama (kebanyakan mouse Bluetooth LE). Centang **Tampilkan semua jenis perangkat Bluetooth** untuk melihat semuanya.
- Pairing hanya bisa dari panel sambung, tidak saat streaming: dialog pairing Android menjeda aplikasi, dan aplikasi yang dijeda menghentikan stream.

| Perangkat | Yang terjadi di Mac |
|---|---|
| Gerakkan mouse | Kursor Mac mengikuti posisi mouse di gambar (absolut, terbatas pada layar TabMon). Panah Android disembunyikan karena kursor Mac sudah tampak di gambar |
| Klik kiri / kanan, tahan lalu geser | Klik kiri / kanan, drag |
| Roda mouse | Scroll ±40 pt per takik, di posisi kursor. Roda menjauh = isi bergeser turun, seperti mouse dengan *natural scrolling* mati |
| Tombol keyboard | Diteruskan satu per satu sebagai tombol Mac: huruf, angka, tanda baca, Return, Tab, Esc, Delete, panah, Home/End/PgUp/PgDn, F1–F12, keypad, dan pengubah (⇧ ⌃ ⌥ ⌘) termasuk kombinasinya. Huruf yang dihasilkan mengikuti layout keyboard di Mac |

- **Ctrl ↔ ⌘ ditukar (default aktif):** Android 7 merebut **⌘/Windows + huruf** untuk pintasan aplikasinya sendiri sebelum aplikasi apa pun menerimanya (diuji 2026-12-25: Meta+C membuka Kontak). Karena itu TabMon menukar keduanya: **Ctrl+C di keyboard = ⌘C di Mac**, Ctrl+Shift+← = ⌘⇧←, dan tombol ⌘/Windows menjadi Control. Matikan centang **Tukar Ctrl ↔ ⌘** di layar Bluetooth untuk perilaku apa adanya.
- Tombol volume dan media keyboard tetap untuk tablet. Saat *compose bar* keyboard virtual terbuka, ketikan keyboard fisik masuk ke kotak itu, bukan langsung ke Mac.
- Klik di HUD, tombol `⌨`, atau lencana kunci tetap bekerja di tablet. Klik kanan mouse tidak pernah dianggap tombol Back, jadi tidak memutus stream.
- Butuh host baru untuk keyboard (pesan `INPUT_HARDWARE_KEY`). Host lama tidak mengiklankan fitur ini, jadi tablet tidak mengirim tombol ke sana dan tidak memutus koneksi. Mouse tetap jalan di host lama karena memakai pesan pointer dan scroll yang sudah ada.
- **Bug ROM SM-T285 (LineageOS 14.1 unofficial `gtexslte`, build 2021-06-11):** `/dev/uhid` dimiliki grup `net_bt_stack`, padahal layanan Bluetooth tidak termasuk grup itu. Akibatnya *semua* mouse/keyboard Bluetooth langsung diputus (`bta_hh_co_open: failed to open uhid, err:Permission denied` di logcat), juga dari Pengaturan Android. Setelah beberapa percobaan gagal, Android juga kehabisan slot HID (`exceeded the maximum supported HID device number 8`) sampai Bluetooth dimatikan dan dinyalakan lagi. TabMon kini mengenali penolakan instan ini dan menjelaskannya. Perbaikan di tablet (sekali, butuh **Opsi pengembang → Akses root → Hanya ADB**): `adb root`, lalu `chown system:bluetooth /dev/uhid`, plus skrip `/system/etc/init/tabmon-uhid.rc` yang mengulangnya setiap boot (dipasang 2026-12-25).
- Kalau **Hubungkan** tidak tersedia di Android tertentu (API tersembunyi berubah), TabMon menawarkan membuka **Pengaturan Bluetooth Android**.

### Kontrol penuh Mac (mouse & keyboard Bluetooth mengontrol seluruh Mac)

Dengan daemon kecil `tabmon-inputd` di tablet, mouse dan keyboard Bluetooth yang dipasangkan ke tablet
mengontrol **seluruh Mac** selama streaming, bukan hanya layar TabMon. Kursornya hanya satu, yaitu kursor
macOS: mouse Bluetooth dan trackpad MacBook menggerakkan kursor yang sama, dan kursor bebas pindah antara
layar tablet dan layar MacBook.

- **Pasang sekali** (butuh **Opsi pengembang → Akses root → Hanya ADB** saat memasang; sesudahnya root boleh dimatikan lagi, init menjalankan daemon setiap boot):
  ```bash
  bash android-app/tools/install-inputd.sh             # build (NDK), pasang, jalankan
  bash android-app/tools/install-inputd.sh --uninstall # hentikan dan hapus
  ```
  Skrip ini juga memasang ulang perbaikan `/dev/uhid` di atas.
- **Cara kerja:** daemon membaca mouse/keyboard Bluetooth dan USB dari `/dev/input`. Hanya selama TabMon streaming dan berada di depan, daemon *mengambil alih* perangkat itu (`EVIOCGRAB`): panah Android hilang dan Android tidak menerima tombolnya. Gerakan relatif dikirim ke host (`INPUT_MOUSE_REL`), dan host menggerakkan kursor macOS dari posisinya saat itu dengan akselerasi ala macOS, dibatasi pada semua layar. Begitu streaming berhenti, aplikasi ke background, atau Kontrol penuh dimatikan, perangkat langsung kembali menjadi mouse/keyboard tablet dan tombol yang masih ditahan dilepas.
- Daemon berjalan sebagai `system:input`, bukan root, dan hanya menerima koneksi dari uid aplikasi TabMon (socket abstrak `@tabmon-input`).
- **Pengaturan** di layar **Mouse & keyboard Bluetooth…** → bagian **Kontrol penuh Mac**: status daemon dan perangkat yang terdeteksi, centang **Mouse & keyboard Bluetooth mengontrol seluruh Mac** (default aktif), dan **Tukar Ctrl ↔ ⌘ di mode ini** (default mati). Android tidak lagi melihat tombolnya, jadi ⌘C dkk. langsung sampai ke Mac tanpa ditukar; nyalakan tukar hanya untuk keyboard PC yang tombol Ctrl-nya ingin dipakai sebagai ⌘. HUD menampilkan `BT: Mac penuh (n)` saat aktif.
- Klik kiri/kanan/tengah, tombol Back/Forward mouse, roda vertikal dan horizontal (mengikuti setelan *natural scrolling* Mac), dan semua tombol keyboard termasuk kombinasi pengubah diteruskan. Caps Lock menjadi status pengubah.
- Butuh host baru (fitur `mouseRelative`). Di host lama atau tanpa daemon, TabMon otomatis kembali ke mode di atas (mouse terbatas pada layar TabMon).
- **Batasan:** selama diambil alih, tombol volume dan media keyboard Bluetooth tidak sampai ke tablet, dan keyboard fisik tidak bisa mengetik ke *compose bar* keyboard virtual. Tombol volume di badan tablet tetap jalan. Lewat Wi-Fi, gerakan kursor mengikuti latensi jaringan (biasanya beberapa ms di LAN).

### File & Terminal (file Home Mac dan terminal Mac dari tablet)

Selama streaming, **ketuk tiga jari** untuk membuka menu, lalu pilih **File & Terminal**. Layar Mac diganti
halaman berisi file manager folder Home Mac dan terminal yang tersambung ke shell Mac. Selama halaman ini
terbuka, video dijeda supaya hemat baterai dan bandwidth, tetapi koneksinya tetap hidup. **← Layar Mac**
(atau tombol Back) mengembalikan layar Mac.

- **Izin di Mac:** fitur ini **mati secara default**. Nyalakan **Izinkan file & terminal dari tablet** di menu
  TabMon (CLI: `tabmon-host --remote-access`). Hanya tablet yang **tersimpan di Mac** (sudah pairing) yang dilayani,
  lewat semua jalur (LAN, Remote, WSS). Mematikan switch langsung menutup transfer dan shell yang berjalan.
- **File:** jelajah Home (folder dulu, lalu nama; centang **Tersembunyi** untuk dotfile), **unduh** ke tablet
  (pilih lokasi simpan), **unggah** satu atau beberapa file dari tablet (nama yang sudah ada tidak ditimpa, jadi
  `nama 2.ext`), **folder baru**, **ganti nama**, **hapus** (masuk ke **Trash** Mac, bisa dikembalikan), dan **buka di
  Mac** (membuka file dengan aplikasi default Mac). Tahan sebuah item untuk menu lengkapnya.
  - Semuanya dibatasi pada folder Home. Path `..`, path absolut, dan symlink yang menunjuk ke luar Home ditolak,
    dan symlink seperti itu tidak ditampilkan.
  - Transfer berjalan per 48 KiB dengan jendela 8 potongan dan bisa dibatalkan. Unggahan ditulis ke file
    sementara lalu dipindahkan saat selesai, jadi unggahan yang putus tidak meninggalkan file setengah jadi.
- **Terminal:** shell login `zsh` penuh di *pty* (emulator Termux), jadi `vim`, `htop`, `less`, `ssh`, dan warna
  berjalan. Ada baris tombol ESC, TAB, CTRL, ALT, panah, HOME/END, PGUP/PGDN, ^C, simbol, **Tempel**, **Salin layar**,
  ukuran huruf A−/A+, ⌨ (keyboard), dan **Shell baru**. Keyboard Bluetooth mengetik langsung ke terminal.
  - **Jendela dan split** seperti iTerm2. Tab di atas terminal adalah jendela: **+** membuka jendela baru, ketuk tab
    untuk pindah, tahan tab untuk menutup jendela beserta shell-nya. **Split kanan** dan **Split bawah** membagi panel
    aktif, dan garis pembatasnya bisa digeser. **Tutup panel** menutup panel aktif beserta shell-nya; `exit` juga
    menutup panelnya. Panel aktif bergaris hijau, dan mengetuk panel lain memindahkan keyboard ke sana. Judul tab
    mengikuti folder kerja shell, dan `·2` berarti jendela itu berisi 2 panel.
  - Tiap panel adalah shell sendiri di Mac, paling banyak **16** per tablet. Mac yang masih memakai TabMon lama hanya
    melayani satu panel: panel lain ditutup saat tersambung, dan tombol split meminta TabMon di Mac diperbarui.
  - Pintasan keyboard Bluetooth: **⌘** atau **Ctrl+Alt** ditambah D (split kanan), ⇧D (split bawah), T (jendela baru),
    W (tutup panel), `[` `]` (panel sebelumnya/berikutnya), ⇧`[` ⇧`]` (jendela sebelumnya/berikutnya), 1–9
    (jendela ke-n). Android baru menahan ⌘+huruf untuk dirinya sendiri, jadi di sana pakai Ctrl+Alt.
  - Di Android 11 ke atas, halaman berhenti di atas keyboard layar, jadi semua panel dan baris tombol tetap terlihat.
    Di Android yang lebih lama, keyboard layar masih menutupi bagian bawah terminal.
  - **Warna seperti iTerm2:** latar, teks, kursor, dan 16 warna ANSI diambil dari profil default iTerm2 di Mac. Kalau
    profil itu memakai warna terpisah untuk mode terang dan gelap, yang dipakai adalah warna untuk mode macOS saat
    tablet tersambung. Warna dibaca ulang setiap kali tablet tersambung. Tanpa iTerm2, terminal memakai warna bawaannya.
  - Shell **tetap hidup 10 menit** saat koneksi putus. Begitu tersambung lagi, setiap panel kembali ke shell-nya dan
    layarnya diputar ulang. Shell yang tidak lagi dipegang tablet (misalnya setelah TabMon ditutup dari Recents)
    diakhiri saat tablet tersambung lagi. Shell ditutup bila switch dimatikan, tablet lain tersambung, atau host
    berhenti.
  - Shell berjalan sebagai user Mac dengan environment bersih (`HOME`, `USER`, `PATH`, `TERM=xterm-256color`, …).
    Tidak ada variabel lain dari host, termasuk token, yang ikut terbawa.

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
- **Uji sentuh tanpa menyentuh macOS:** jalankan `tabmon-host --test-pattern`, lalu sambungkan tablet.
  - Dalam mode ini sentuhan hanya dicatat di log host (`Sentuhan (uji, tidak dikirim ke macOS): …`), jadi tidak perlu izin Accessibility.
  - `bash android-app/tools/touch-probe.sh [dtap|tap2|tap3|scroll|flick|pinch|swipe3u|swipe3d|swipe3l|swipe3r|swipe3|all|tap:X,Y|scroll:Y,DY|swipe3:DX,DY,MS,TAHAN|wheel:X,Y,N|rclick:X,Y|combo]` memainkan gerakan satu sampai tiga jari sebagai event layar sentuh sungguhan. `adb shell input` hanya punya satu jari. `wheel`, `rclick` dan `combo` meniru mouse dan keyboard Bluetooth (roda mouse, klik kanan, Ctrl+C dan Ctrl+Shift+← dengan pengubah ditahan); dengan host `--test-pattern` hasilnya terbaca sebagai baris `keyboard fisik …` di log host, tanpa isi ketikan.
  - `bash android-app/tools/fake-bt-input.sh` (butuh adb root) membuat mouse + keyboard Bluetooth palsu lewat `uinput` dan memainkan skrip tetap: gerak, klik kiri/kanan/tengah, Back, roda, Meta+C, Ctrl+Shift+←. Dengan host `--test-pattern` dan Kontrol penuh aktif, log host menampilkan baris `mouse fisik …`, `roda mouse fisik …` dan `keyboard fisik …`, tanpa menggerakkan Mac.
- **Kabel USB (tanpa Wi-Fi / latensi paling stabil):**
  1. Nyalakan **USB debugging** di SM-T285 dan colokkan kabel USB ke Mac (pastikan `adb` terpasang di Android SDK / Homebrew).
  2. Di `TabMon.app`, nyalakan switch **Kabel USB (adb reverse)** (sebelum menekan switch utama) — atau via CLI: `tabmon-host --usb` (tambahkan `--usb-serial <serial>` bila lebih dari 1 perangkat adb terhubung).
  3. Status **USB** berubah menjadi `Siap · SM-T285 (127.0.0.1:47910)` dan segmen QR **`USB`** otomatis tersedia.
  4. Di tablet, ketuk tombol **Kabel USB** lalu masukkan PIN (atau ketuk **Scan QR** dan arahkan ke tab `USB`). Transport otomatis dikunci ke **TCP** langsung lewat `adb reverse` (`~1 ms`), sedangkan mode `LAN`, `VPN`, dan `WSS` tetap berfungsi seperti biasa.
- **Unit test:**
  - `cd mac-host && swift test` (142 test, termasuk 4 test protokol kamera, 4 test mode kabel USB, 13 test filter kunci Mac, 3 test swipe mengikuti jari, dan 4 test pengenal Space bergeser);
  - `bash android-app/test.sh` (117 test): 29 test protokol/reassembler, 1 test protokol kamera, 9 test loopback klien (termasuk sesi WebSocket), 52 test pengenal gerakan sentuh (termasuk 10 test zoom cubit & anti-bentrok scroll dan 5 test swipe mengikuti jari), 3 test decoder IMA-ADPCM, 5 test host tersimpan, 7 test WebSocket RFC 6455, 2 test QR payload (`lan`, `remote`, `wss`, `usb`), 6 test pairing perangkat, dan 3 test geser layar di balik keyboard.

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

## Memakai dari Jaringan Berbeda (Remote / Antar Negara)

TabMon sendiri mengirim video, audio, sentuhan, dan ketikan keyboard **tanpa enkripsi** agar ringan di SM-T285. Karena itu:
- **Lintas subnet / VLAN lokal:** tidak perlu VPN. Isi IP Mac secara manual (atau pilih dari **Host tersimpan**). Jika router memblokir UDP lintas subnet, tablet otomatis pindah ke TCP.
- **Lewat internet / antar negara (tanpa VPS):** gunakan **ZeroTier Personal** (gratis s/d 10 perangkat pribadi, 1 jaringan, *NAT traversal* otomatis + E2EE bawaan):
  1. Buat akun gratis di `my.zerotier.com` dan buat 1 jaringan (catat **Network ID** 16 digit).
  2. Di Mac: pasang ZeroTier, join Network ID, lalu setujui (*Authorize*) di dashboard. Alamat IP ZeroTier otomatis muncul di baris **VPN** pada `TabMon.app` dan banner CLI `tabmon-host`.
  3. Di **SM-T285 (Android 7.1.2 / API 25):** pasang **ZeroTier One v1.12.x** (rilis terbaru v1.14+/v1.16+ sudah mewajibkan Android 8.0 / API 26+). Join Network ID yang sama, lalu *Authorize* di dashboard.
     - *Catatan keamanan:* `v1.12.x` adalah rilis lama yang tidak lagi mendapat update keamanan terbaru.
  4. Jalankan host dengan `--remote` (dan opsional `TABMON_SECRET="passphrase-panjang-12+-karakter"` atau tombol **PIN / Kunci…** di `TabMon.app`).
  5. Di tablet, centang **Mode Remote (VPN / lintas jaringan)**, masukkan IP ZeroTier Mac, simpan ke **Host tersimpan**, masukkan secret, lalu hubungkan.
- **Alternatif lebih baru (jika punya IP publik/IPv6 rumah atau VPS kecil):** gunakan **WireGuard resmi**, karena masih mendukung penuh **Android 7.0 (API 24+)** dan terus mendapat update keamanan. *(Tailscale & NetBird resmi saat ini wajib Android 8.0 / API 26+.)*
- **Cloudflare Tunnel (`WSS :443`, untuk Wi-Fi publik ketat yang memblokir VPN/UDP seperti `STARBUCKS WIFI`):**
  1. Pasang `cloudflared` di Mac: `brew install cloudflared`. *(Tablet SM-T285 tidak perlu aplikasi VPN apa pun.)*
  2. **Quick Tunnel** (tanpa akun/domain Cloudflare; URL berubah setiap start):
     - Di `TabMon.app`: matikan switch utama → nyalakan **Cloudflare Tunnel (WSS :443)** → nyalakan lagi switch utama. Salin **URL `wss://…trycloudflare.com`** dan passphrase 16 karakter yang tampil di popover.
     - Atau via CLI: `.build/release/tabmon-host --tunnel` (tambahkan `TABMON_SECRET="passphrase-12+-karakter"` bila ingin passphrase tetap).
  2b. **Alamat tetap tanpa domain (relay workers.dev, disarankan untuk Quick Tunnel):** URL Quick Tunnel berubah setiap TabMon di Mac dimulai ulang. Relay ini memberi tablet satu alamat yang tidak berubah.
     - Sekali saja, di akun Cloudflare gratis: `npm i -g wrangler && wrangler login`, lalu `bash cloudflare-relay/deploy.sh`. Skrip ini memasang Worker kecil `tabmon-relay-<acak>` dan menulis `~/Library/Application Support/TabMon/tunnel-relay.json` (izin 0600, berisi alamat relay dan token pendaftaran yang tidak pernah dicetak).
     - Setiap kali Quick Tunnel siap, `TabMon.app` / `tabmon-host --tunnel` mendaftarkan hostname trycloudflare.com yang baru ke relay. Popover, QR, dan log lalu menampilkan **`wss://tabmon-relay-….workers.dev`**, bukan URL trycloudflare.
     - Di tablet, scan QR **WSS** (atau isi alamat relay) **sekali**. Setelah itu Mac boleh keluar, restart, atau berganti jaringan: tablet yang sudah tersimpan tersambung lagi lewat alamat yang sama, tanpa scan ulang. Passphrase juga tidak perlu diisi lagi karena tablet sudah tersimpan sebagai perangkat.
     - Relay hanya meneruskan WebSocket. Pairing TabMon (passphrase ≥ 12 karakter atau kunci perangkat) tetap menjaga sesi. Satu relay melayani satu Mac. Kalau relay tidak bisa dihubungi, host mencoba 4 kali lalu menampilkan URL trycloudflare biasa sebagai cadangan.
     - Cek: `curl https://<alamat-relay>/_tabmon/health`. Ganti token: `deploy.sh --new-token`. Hapus: `deploy.sh --remove`.
  3. **Named Tunnel** (domain sendiri di Cloudflare; URL tetap untuk *Host tersimpan*):
     - Via token: `export CLOUDFLARED_TUNNEL_TOKEN="..."` lalu jalankan `tabmon-host --tunnel-token-env` (atau buka `TabMon.app` dengan env tersebut). Token diteruskan lewat env `TUNNEL_TOKEN` ke child process, tidak pernah lewat argumen CLI atau `UserDefaults`.
     - Via config lokal (`~/.cloudflared/config.yml`): `tabmon-host --tunnel-name <nama-tunnel>`.
     - Via `cloudflared` manual terpisah: `tabmon-host --tunnel-url wss://tabmon.domainanda.com`.
  4. Di **SM-T285**, isi URL `wss://...` langsung di kolom alamat (aplikasi otomatis mengunci transport ke **TCP + TLS**, `Mode Remote`, default `30 fps / 1 Mbps`, audio mati, dan meminta **Passphrase Tunnel ≥ 12 karakter**).
  5. **Catatan keamanan & *fair use*:** listener WebSocket hanya mengikat `127.0.0.1:47911` (tanpa Bonjour), PIN 6 digit ditolak, `ws://` non-loopback ditolak, dan *keepalive* `PING` dikirim tiap 2 detik (aman di bawah timeout 100 detik Cloudflare). Jaga bitrate ringan (`0,5–1 Mbps`) sesuai kebijakan *fair use* Cloudflare dan patuhi kebijakan Wi-Fi yang digunakan.
- **Ekspektasi latensi antar negara:** umumnya **120–300 ms** (RTT internet + ~45 ms decode SM-T285); cocok untuk terminal, dokumen, dashboard, dan kontrol ringan pada **15–30 fps / 0,5–1 Mbps**.

## Checklist verifikasi di SM-T285

- [ ] **Glass-to-glass:**
  - Untuk pengukuran, pilih sementara **Share entire screen** (mirror) untuk layar TabMon, supaya stopwatch milidetik (misalnya di browser) tampil di MacBook dan tablet sekaligus.
  - Foto keduanya bersamaan dengan kamera HP, ≥10 kali. Selisih angkanya adalah latensi; ambil mediannya.
  - Setelah selesai, kembalikan ke Extend.
- [ ] **Ketik di layar yang diam** (misalnya di TextEdit di layar tablet): setiap huruf langsung muncul, tidak menunggu gerakan berikutnya.
- [ ] **Swipe di laptop:** pindah Space di layar MacBook, termasuk ke Space yang lama tidak dibuka. Layar tablet diam dan tidak muncul blok hitam, baik saat bergeser maupun sesudahnya.
- [ ] **Uji 30 menit:** geser jendela dan scroll teks. Pantau `adb logcat -s TabMon` (`tampil`, `hilang`, `input penuh`) dan suhu tablet.
- [ ] **Fallback:**
  - pilih TCP di aplikasi, gambar tetap jalan;
  - tanpa izin Local Network, tablet pindah ke TCP dalam ~3 detik;
  - pilih 30 fps, HUD menunjukkan 30.
- [ ] **Reconnect:**
  - matikan dan nyalakan Wi-Fi tablet, sambungan pulih sendiri (backoff 1/2/4 detik);
  - restart `tabmon-host` dengan `--pin` yang sama, tablet menyambung lagi.
- [ ] **Latar belakang:**
  - Home atau pindah aplikasi, lalu buka TabMon lagi → layar Mac langsung tampil, tanpa "memverifikasi PIN" dan tanpa sambung ulang (port sesi di Mac tetap sama);
  - matikan layar tablet sebentar lalu nyalakan → sama;
  - tutup TabMon dari Recents → sesi putus dalam ~1 detik dan notifikasi hilang;
  - **Putuskan** di notifikasi → sesi putus dan notifikasi hilang; membuka TabMon menampilkan layar sambung.
- [ ] **Mouse & keyboard Bluetooth:** pasangkan lewat **Mouse & keyboard Bluetooth…**, status menjadi **Tersambung**. Saat streaming: mouse menggerakkan kursor Mac, klik kiri/kanan dan roda bekerja; di TextEdit, ketikan muncul, Ctrl+C / Ctrl+V menyalin dan menempel, Shift+panah memilih teks, Esc menutup dialog.
- [ ] **Kontrol penuh Mac** (setelah `install-inputd.sh`, `TabMon.app` baru): layar Bluetooth menunjukkan daemon berjalan dan mouse/keyboard terdeteksi; saat streaming HUD `BT: Mac penuh`, panah Android hilang, kursor Mac bisa pindah ke layar MacBook, trackpad Mac menggerakkan kursor yang sama (tetap satu kursor), arah roda sama dengan trackpad, ⌘C dari keyboard menyalin di Mac tanpa membuka Kontak; tekan Home → mouse kembali jadi mouse tablet.
- [ ] **Audio** (host baru):
  - default awal mati; centang **Putar audio Mac di tablet** lalu putar video/musik di Mac → suara terdengar di tablet tanpa mengganggu video;
  - ketuk 3 jari → tombol **Audio: Aktif / Mati** mematikan dan menyalakan audio live tanpa reconnect;
  - speaker Mac tetap bisa menyala (kecilkan/mute manual di Mac bila tidak ingin suara dobel);
  - uji di mode TCP cadangan dan mode UDP (`TabMon.app`);
  - tekan Home lalu buka TabMon lagi → audio berhenti saat pause dan kembali jalan saat dibuka lagi.
- [ ] **Lintas jaringan / Remote (ZeroTier atau hotspot HP):**
  - lepas SM-T285 dari Wi-Fi rumah dan sambungkan ke hotspot 4G/5G HP (keduanya join jaringan ZeroTier yang sama);
  - `TabMon.app` / CLI `--remote` menampilkan alamat VPN terpisah dari LAN;
  - tablet tersambung lewat **Host tersimpan** memakai passphrase ≥ 12 karakter di `15/30 fps` & `0,5–1 Mbps`, dan reconnect pulih saat jaringan tablet dimatikan-nyalakan;
  - memasukkan IP publik polos (mis. `1.1.1.1`) memunculkan banner peringatan kuning di tablet;
  - mode LAN lama (mDNS + PIN 6 digit) tetap normal tanpa regresi.
- [ ] **Cloudflare Tunnel (`WSS :443`):**
  - nyalakan Quick Tunnel di Mac (hotspot), sambungkan SM-T285 di Wi-Fi ketat (`STARBUCKS WIFI`, ZeroTier mati) ke `wss://*.trycloudflare.com` dengan passphrase ≥ 12 karakter;
  - verifikasi HUD menampilkan `WSS`, video jalan di `15/30 fps` & `0,5–1 Mbps`, sentuhan berfungsi, audio opsional jalan, dan reconnect pulih saat Wi-Fi dimatikan-nyalakan;
  - verifikasi `ws://example.com` dan PIN 6 digit ditolak saat memakai tunnel, dan mode LAN (`47910` + UDP) tetap normal.
- [ ] **Keyboard tablet menutupi layar:**
  - mode Sentuh: ketuk kolom teks di bagian bawah layar Mac, buka keyboard → kolom itu naik ke atas keyboard dan ketikan masuk ke sana;
  - geser dua jari ke bawah/atas di atas keyboard → gambar turun/naik, lalu setelah mentok Mac ikut tergulir;
  - ketuk sesuatu saat gambar sedang naik → klik mendarat di titik yang disentuh; tutup keyboard → gambar kembali penuh.
- [ ] **Kunci Mac:**
  - `tabmon-host --lock-test`: keyboard, trackpad, klik, scroll dan tombol volume Mac diam; kursor tetap bergeser sendiri; Ctrl+C membuka kunci;
  - ulangi, buka dengan 5 klik cepat di trackpad;
  - dari tablet: **Kunci Mac** → lencana 🔒 muncul, sentuhan tablet tetap mengontrol Mac, trackpad Mac diam;
  - Ctrl+C di Mac → toast "dibuka dari Mac (Ctrl+C)" di tablet; Ctrl+C dari keyboard virtual tablet tidak membuka kunci;
  - kunci lagi lalu matikan Wi-Fi tablet → dalam ±5 detik trackpad Mac hidup lagi;
  - klik kolom password di Mac saat terkunci → peringatan Secure Input di tablet dan menu bar.
- [ ] **File & Terminal:**
  - switch mati → menu tiga jari tidak menampilkan **File & Terminal**; nyalakan → tombol muncul;
  - buka halaman → video Mac berhenti, isi Home tampil; **← Layar Mac** → gambar kembali;
  - folder baru, ganti nama, hapus (cek item ada di Trash Mac), unggah foto dari tablet, unduh file ke tablet, buka file di Mac;
  - terminal: `ls`, `vim` (ESC/:wq dari baris tombol), `htop`, putar tablet (ukuran terminal ikut berubah);
  - **Split kanan**, **Split bawah**, dan **+** → tiap panel punya shell sendiri (`tty` berbeda) dan `tput cols`
    sesuai lebarnya; geser pembatas; `exit` di satu panel → panel itu hilang; tahan tab → jendela tertutup;
  - keyboard layar terbuka (Android 11+) → panel paling bawah dan baris tombol tetap di atas keyboard;
  - keyboard Bluetooth: Ctrl+Alt+D, Ctrl+Alt+T, Ctrl+Alt+W, Ctrl+Alt+] dan Ctrl+Alt+1 bekerja;
  - warna terminal sama dengan iTerm2 di Mac (latar, teks, warna prompt), juga di panel split baru dan sesudah `reset`;
  - matikan Wi-Fi tablet sebentar → setelah tersambung lagi, semua jendela dan panel kembali dengan isi layarnya.
- [ ] **Clipboard tablet ke Mac:**
  - saat menyambung, clipboard Mac tidak berubah;
  - salin teks di browser tablet → toast **Disalin ke Mac** langsung muncul di SM-T285 (Android 7), atau begitu TabMon dibuka lagi di Android 10+; ⌘V di TextEdit Mac menempelkan teks itu, chip menulis **Terakhir HH:mm · N karakter**;
  - pilih teks → **Salin ke Mac** di menu teks, dan **Bagikan → Salin ke Mac** → keduanya masuk tanpa membuka TabMon;
  - teks dengan emoji dan huruf non-Latin tetap utuh; teks > 64 KB ditolak dengan toast;
  - matikan switch di Mac → **Salin ke Mac** menjawab "Nyalakan \"Clipboard tablet ke Mac\"…" dan clipboard Mac tidak berubah.
- [ ] **Ctrl+C di host:** layar virtual hilang dan jendela kembali ke MacBook.
- [ ] **Sentuh** (setelah izin Accessibility):
  - ketuk ikon/tombol; ketuk dua kali sebuah file di Finder untuk membukanya;
  - geser jendela lewat judulnya; pilih teks dengan sentuh-geser;
  - tahan dan ketuk dua jari: menu klik kanan muncul;
  - scroll dua jari di Safari: halaman bergerak searah jari, dan usapan cepat meluncur;
  - geser tiga jari atas/bawah/kiri/kanan: Mission Control, App Exposé, dan pindah Space kanan/kiri, semuanya bergerak mengikuti jari;
  - geser tiga jari setengah lalu lepas diam: Space kembali; *flick* pendek: Space pindah;
  - cabut izin Accessibility: HUD menunjukkan `menunggu izin`, dan layar tetap tampil.

## Keamanan

- PIN 6 digit dibuat acak setiap start. Pairing memakai HMAC-SHA256 dengan nonce 32 byte per koneksi, jadi PIN tidak pernah dikirim lewat jaringan.
- Percobaan PIN dibatasi: 5 kali gagal per IP dalam 60 detik membuat IP itu diblokir 30 detik.
- Datagram video dicocokkan dengan `sessionId` 64-bit dan IP tablet. Paket lain dibuang.
- **Video tidak dienkripsi** (supaya CPU tablet tidak terbebani). Pakai hanya di Wi-Fi pribadi yang tepercaya.
- **Kontrol sentuh berarti tablet bisa mengklik dan scroll di Mac**, seperti mouse.
  - Host hanya menerimanya setelah autentikasi PIN, hanya dari tablet yang memintanya saat tersambung, dan hanya bila aplikasi terminal punya izin Accessibility.
  - Perintah sentuh juga tidak dienkripsi.
  - Orang yang menyadap handshake di Wi-Fi yang sama bisa menebak PIN 6 digit secara offline, lalu menyamar sebagai tablet.
  - Di Wi-Fi bersama atau publik, jalankan host dengan `--no-input`, atau jangan dipakai sama sekali.
- **QR pairing memuat PIN/passphrase aktif** (`tabmon://connect?mode=<lan|remote|wss>&host=...&port=...&secret=...`). Jangan bagikan atau screenshot QR tersebut; gambar QR otomatis dihapus dari memori saat host dihentikan. Di Android, `ScanQrActivity` menolak PIN 6 digit untuk `wss` serta `ws://` non-loopback, dan tidak pernah mencatat atau menyimpan isi QR ke log maupun disk.
- **Kunci Mac** mematikan input lokal Mac, tetapi tidak memberi tablet hak baru: tablet yang lolos autentikasi memang sudah bisa mengontrol Mac. Ctrl+C dan 5 klik di Mac selalu membuka kunci dan tidak bisa dimatikan dari tablet, jadi orang di depan Mac selalu bisa mengambil alih. Event tap melihat ketikan lokal selama terkunci, tetapi hanya mencocokkan Ctrl+C dan hanya menghitung jumlah event; isinya tidak pernah dicatat.
- Hanya satu tablet aktif. Tablet lain ditolak BUSY selama tablet aktif masih berkomunikasi dalam 4 detik terakhir; tablet dengan IP yang sama boleh langsung mengambil alih.
- Log tidak memuat PIN maupun isi layar. Aplikasi tidak menyimpan PIN.
- **File & Terminal memberi tablet akses penuh ke folder Home dan shell sebagai user Mac.** Karena itu fitur ini mati secara default, hanya untuk tablet yang tersimpan (pairing), dan bisa dimatikan kapan saja dari menu TabMon. Data file dan terminal lewat kanal kontrol yang sama: terenkripsi di WSS, tetapi **tidak terenkripsi di LAN/Remote**. Nyalakan hanya di jaringan tepercaya.
- **Clipboard tablet ke Mac** hanya menulis ke clipboard Mac; tablet tidak bisa membaca clipboard Mac. Teks lewat kanal kontrol: terenkripsi di WSS, tetapi **tidak terenkripsi di LAN/Remote**. Matikan switch-nya bila menyalin password atau data rahasia di tablet saat tersambung lewat jaringan yang tidak tepercaya.

## Batasan yang diketahui

- **TabMon Camera** butuh akun Apple Developer Program berbayar. macOS 14 ke atas hanya menerima kamera virtual berupa *Camera Extension* (System Extension), dan Xcode menolak kapabilitas itu untuk *Personal Team* ("Personal development teams … do not support the System Extension capability"). Dengan Personal Team, `build-app.sh` melewati ekstensi itu.
  - Penggantinya, plug-in DAL, butuh satu langkah di Recovery dan hanya termuat di aplikasi yang menerima plug-in, seperti Zen dan CapCut. Discord desktop, Chrome, Safari, Zoom, Teams, WhatsApp, Telegram, dan FaceTime menolaknya (lihat **Kamera tablet ke Mac**).
  - MatePad (Android 12) tidak punya mode webcam USB (UVC); fungsi USB-nya hanya HiSuite, MTP, dan mass storage.
- `CGVirtualDisplay` adalah API privat macOS dan bisa berubah di update besar macOS. Semuanya terisolasi di `VirtualDisplayManager.swift`, sehingga mudah disesuaikan tanpa menyentuh capture, encoder, atau jaringan.
- Izin Screen Recording, Local Network, dan Accessibility harus diberikan manusia, sekali saja.
- Tanpa mirror otomatis, pilihan Extend atau Share entire screen harus diberikan manusia setiap kali host dijalankan, karena macOS tidak mengingatnya untuk layar virtual.
- Saat Share entire screen dipilih, layar Mac sempat turun ke ukuran tablet sekitar 2 detik sebelum host membalik mirror-nya.
- Decoder SM-T285 menyumbang ~45 ms saat gerakan terus-menerus di 60 fps. Saat menyentuh, gambar di tablet tertinggal sejauh itu di belakang jari.
- Kontrol sentuh belum mendukung pinch-zoom dan klik tengah. Tanpa `tabmon-inputd`, mouse Bluetooth juga belum meneruskan klik tengah dan tombol samping, dan kursornya terbatas pada layar TabMon (Android 7 belum punya *pointer capture*); dengan **Kontrol penuh Mac** keduanya teratasi.
- Pengenal Space bergeser bergantung pada cara macOS 27 menata jendela desktop selama animasi. Kalau versi macOS berikutnya mengubahnya, blok hitam bisa muncul lagi saat Space di laptop bergeser. Frame tetap dikirim seperti biasa, jadi tidak ada risiko layar tablet membeku.

## Rilis dan CI

- **CI** (`.github/workflows/ci.yml`) berjalan di setiap push ke `main` dan setiap pull request:
  `swift test` + `TabMon.app` di macOS, test JVM + APK + `tabmon-inputd` di Linux. Hasil build bisa
  diunduh dari halaman run selama 7 hari.
- **Rilis** (`.github/workflows/release.yml`) berjalan saat tag `v*` di-push. Versi diambil dari tag:
  `CFBundleShortVersionString` dan `versionName` = `X.Y.Z`, nomor build dan `versionCode` = jumlah commit.

```bash
git tag -a v0.2.0 -m "TabMon 0.2.0"
git push origin v0.2.0      # Actions membangun dan menerbitkan release-nya
```

APK rilis ditandatangani dengan kunci dari secret repo `ANDROID_KEYSTORE_BASE64`,
`ANDROID_KEYSTORE_PASSWORD`, dan `ANDROID_KEY_ALIAS`. Simpan cadangan keystore-nya: tanpa kunci yang
sama, versi baru tidak bisa dipasang di atas versi lama. `TabMon Camera` (system extension) tidak
ikut di build rilis, karena butuh tim Apple Developer Program berbayar.

## Struktur repo

```text
mac-host/      Swift package: TabMonCore (protokol, Annex-B, rewrite SPS), TabMonHostLib (runtime host bersama),
               TabMonApp (menu bar app tanpa Terminal), TabMonHost (CLI),
               TabMonVirtualDisplay (shim Obj-C CGVirtualDisplay), Drivers/TabMonMic (driver audio "TabMon Mic"),
               build-app.sh, tools/, Tests/
android-app/   AndroidManifest.xml, res/, libs/ (zxing-core-3.5.4.jar), src/main (aplikasi), src/test (unit test, smoke client),
               tools/ (probe decoder, probe sentuh, generator ikon), build.sh, test.sh, smoke.sh
docs/          Spesifikasi desain dan rencana implementasi
```
