# Mode "Kontrol penuh": mouse & keyboard Bluetooth tablet mengontrol seluruh Mac — Plan

> Status: **rencana, belum dieksekusi** (2026-12-25). Menunggu persetujuan pengguna.

**Goal:** Selama mouse atau keyboard Bluetooth tersambung ke tablet dan tablet streaming, perangkat itu
mengontrol **seluruh Mac** (layar MacBook dan layar RevDesk), seperti mouse yang dicolok langsung ke Mac.
Trackpad dan keyboard Mac tetap bekerja. Hanya ada **satu kursor**, yaitu kursor macOS: tidak ada
panah Android dan tidak ada kursor kedua.

## Kenapa mode sekarang belum bisa

Sejak commit `4919b48`, mouse Bluetooth bekerja **absolut**: posisi panah Android di layar tablet dipetakan
ke layar RevDesk.

- Panah Android mentok di tepi layar tablet, jadi kursor Mac tidak bisa keluar ke layar MacBook.
- Android 7 (API 25) belum punya *pointer capture*, yang baru ada di API 26. Aplikasi biasa tidak bisa
  mendapat gerakan mouse relatif tanpa batas, dan tidak bisa memindahkan panah Android.
- Android 7 merebut ⌘/Windows + huruf (misalnya ⌘C membuka Kontak) sebelum aplikasi menerimanya. Ini alasan
  default tukar Ctrl ↔ ⌘ sekarang.

## Ide inti: baca mouse/keyboard langsung dari kernel, lalu "grab"

Pada 2026-12-25 terbukti bahwa mouse Bluetooth muncul sebagai `/dev/input/event7` ("BT5.1 Mouse") setelah
perbaikan `/dev/uhid`. Device evdev ini memberi data mentah, yaitu `REL_X/REL_Y`, tombol, roda, dan kode tombol
keyboard Linux. Data ini relatif dan tanpa batas tepi.

Dengan `ioctl(EVIOCGRAB)`, Android **berhenti menerima** perangkat itu selama di-grab. Efeknya:
- panah Android hilang dengan sendirinya, sehingga kursor tinggal satu;
- tidak ada pintasan Android yang merebut ⌘ + huruf;
- klik kanan tidak lagi jadi Back.

Aplikasi biasa tidak boleh membuka `/dev/input/*` (`root:input 0660`). Karena itu dipakai **daemon kecil**
yang berjalan sebagai bagian dari sistem. Root lewat ADB sudah aktif, dan `/system/etc/init/` sudah
dipakai untuk perbaikan uhid.

```text
BT mouse/keyboard ──► /dev/input/eventN ──► revdesk-inputd (init service, grup input)
                                                 │  EVIOCGRAB hanya saat diminta aplikasi
                                                 ▼  LocalSocket "@revdesk-input" (abstrak, hanya uid aplikasi RevDesk)
                                          RevDesk app (MainActivity)
                                                 │  ControlClient (koneksi TCP/UDP yang sudah ada)
                                                 ▼
                                          Mac host: InputInjector ──► CGEvent di posisi kursor macOS saat ini
```

### Satu kursor, dua sumber
- Host selalu membaca posisi kursor macOS yang sebenarnya, lalu menambahkan delta mouse Bluetooth. Logika
  ini sudah ada untuk mode trackpad (`moveRelative` + `currentCursor`). Kalau trackpad Mac menggeser kursor,
  mouse Bluetooth melanjutkan dari posisi itu, dan sebaliknya. Hanya ada satu kursor, yaitu milik macOS.
- Di layar RevDesk, kursor tampak karena ScreenCaptureKit merekamnya (`showsCursor`). Panah Android tidak
  pernah muncul karena device di-grab.
- **Kunci Mac** (fitur lama) tetap opsional. Kalau dikunci, trackpad Mac mati dan hanya mouse Bluetooth
  yang bergerak. Defaultnya tidak dikunci, sesuai permintaan bahwa Mac tetap bisa bergerak.

### Kapan grab aktif
- Grab aktif **hanya saat streaming** dan mode **Kontrol penuh Mac** menyala (default menyala bila daemon
  tersedia).
- Kalau tidak streaming, aplikasi di-pause, socket putus, atau aplikasi crash, daemon langsung melepas grab.
  Grab juga lepas otomatis saat fd ditutup. Mouse lalu kembali menjadi mouse tablet biasa, jadi tablet tidak
  pernah "kehilangan" mouse.
- Tanpa daemon (misalnya ROM lain atau belum dipasang), aplikasi memakai mode absolut yang sekarang.

## Tugas

### Task 1 — Protokol: gerakan mouse mentah (TDD, Swift + Java)
- Pesan baru `INPUT_MOUSE_REL` (0x1D), tablet → host: `[dx:i16][dy:i16][buttons:u8][wheelV:i8][wheelH:i8]`.
  Satuannya *count* mouse mentah (bukan pecahan layar), dan `buttons` = kiri / kanan / tengah / samping.
- Bit `CAP_MOUSE_REL` (1<<6) / `FEATURE_MOUSE_REL` (1<<2). Tablet baru mengirim pesan ini setelah host
  mengiklankan fitur tersebut, jadi host lama tidak putus.
- Golden vector yang sama di `ProtocolTests.swift` dan `BluetoothInputTest.java`.

### Task 2 — Host: mouse relatif di seluruh Mac
- `InputInjector.mouseRelative(_:)`:
  - posisi = kursor macOS sekarang (`CGEvent(source:nil).location`) + delta yang sudah diakselerasi;
  - dijepit ke gabungan semua layar online (`onlineDisplayBounds`, sudah ada), sehingga kursor bebas
    berpindah antara layar MacBook dan RevDesk;
  - mengirim `mouseMoved` / `leftMouseDragged` dengan `mouseEventDeltaX/Y` diisi, supaya game dan aplikasi
    3D juga menerima delta.
- Akselerasi mengikuti kurva macOS (`com.apple.mouse.scaling` dibaca dari defaults), dengan fallback kurva
  sederhana. Kurvanya fungsi murni di `RevDeskCore` agar bisa diuji.
- Tombol ditekan dan dilepas **di posisi kursor saat ini**: kiri, kanan, dan klik tengah (`otherMouseDown`,
  baru). Klik ganda memakai `ClickCounter` yang ada.
- Roda mouse: `scrollWheel` diskret (`units: .line`, tanpa phase). Dengan begitu macOS sendiri yang
  menerapkan setelan *natural scrolling* untuk mouse, tidak lagi dipaksa arah sentuhan.
- Saat sesi berakhir, `reset()` melepas tombol mouse yang masih ditahan (sama seperti tombol keyboard).

### Task 3 — Daemon `revdesk-inputd` (di tablet)
- **Native C**, dibangun dengan NDK r27 yang sudah terpasang (`armeabi-v7a`, ±20 KB), karena butuh `ioctl`
  dan `inotify`. Sumber di `android-app/inputd/`, dibangun oleh `build.sh` atau skrip terpisah.
- Fungsi:
  - memantau `/dev/input` (inotify) dan memilih device Bluetooth/USB yang mouse (`REL_X`) atau keyboard
    (`KEY_A`…);
  - layar sentuh, `sec_touchkey`, `sci-keypad`, dan sensor tidak pernah disentuh. Device disaring
    berdasarkan `bus == BUS_BLUETOOTH/BUS_USB`, karena uhid melaporkan bus aslinya;
  - membuka `@revdesk-input` (LocalSocket abstrak). Hanya uid aplikasi `com.revdesk.client` yang diterima
    (`SO_PEERCRED`);
  - perintah dari aplikasi: `GRAB on/off` dan `LIST` (nama + jenis device). Event dikirim ke aplikasi dalam
    batch per `SYN_REPORT`: delta mouse, tombol, roda, dan kode tombol keyboard Linux + down/up/repeat;
  - socket putus berarti grab dilepas.
- Dipasang lewat `init` (`/system/etc/init/revdesk-inputd.rc`: `service revdesk-inputd /system/bin/revdesk-inputd`,
  `user system`, `group input`, `class late_start`), bersama perbaikan uhid. Skrip `android-app/tools/install-inputd.sh`
  menjalankan `adb root` → remount → salin → `start revdesk-inputd`, dan juga punya perintah `--uninstall`.

### Task 4 — Aplikasi: memakai daemon
- `InputDaemonClient` (LocalSocket, thread sendiri, reconnect): `available()`, `setGrab(bool)`, dan
  callback event ke thread utama.
- `MainActivity`:
  - saat streaming + host punya `FEATURE_MOUSE_REL` + toggle aktif, kirim `GRAB on`;
  - event mouse diteruskan sebagai `sendMouseRel`;
  - event keyboard diteruskan sebagai `INPUT_HARDWARE_KEY` yang sudah ada, dengan tabel baru **kode Linux → kVK**
    (`HardwareKeys.macKeyCodeFromLinux`, murni dan diuji). Pengubah dihitung sendiri dari tombol yang
    ditahan, tidak lagi dari meta state Android;
  - saat `onPause` / `stopStreaming` / jendela kehilangan fokus, kirim `GRAB off`;
  - tukar Ctrl ↔ ⌘ di mode ini default **mati**, karena Android tidak lagi merebut ⌘. Pilihan tetap ada.
- Layar Bluetooth mendapat bagian **Kontrol penuh Mac**:
  - status daemon ("Aktif" / "Belum terpasang — jalankan install-inputd.sh");
  - toggle **Mouse & keyboard Bluetooth mengontrol seluruh Mac**;
  - daftar device yang dibaca daemon.
- HUD: label kecil `BT: Mac penuh` / `BT: layar tablet` supaya mode yang aktif terlihat jelas.

### Task 5 — Uji & dokumentasi
- Unit: kurva akselerasi, tabel Linux → kVK, encode/decode `INPUT_MOUSE_REL`, dan parser batch event daemon
  (bagian murni di C diuji di Mac dengan `clang`, atau di Java).
- End-to-end di SM-T285 dengan host `--test-pattern`. Log host harus menunjukkan gerakan relatif, klik di
  kursor, roda, dan ⌘C asli tanpa membuka Kontak. `getevent` juga harus menunjukkan device di-grab
  (Android tidak menerima event).
- Uji oleh pengguna di Mac asli:
  - kursor berpindah mulus dari layar RevDesk ke layar MacBook dan kembali;
  - trackpad Mac tetap menggerakkan kursor yang sama;
  - di layar tablet hanya ada satu kursor;
  - natural scrolling mouse mengikuti setelan Mac.
- README: bagian **Kontrol penuh Mac**, cara pasang daemon, cara melepas, dan batasannya.

## Risiko & keputusan terbuka
1. **Daemon butuh root sekali pasang**, lewat ADB root yang sudah aktif. Setelah terpasang, root ADB boleh
   dimatikan lagi. Kalau ROM di-flash ulang, daemon harus dipasang lagi.
2. Gerakan mouse lewat Wi-Fi menambah latensi jaringan (biasanya 5–30 ms, kadang lonjakan sampai ~200 ms
   saat AWDL aktif). Lewat mode Kabel USB jauh lebih halus. Untuk meredam lonjakan, host menggabungkan
   delta yang datang bertumpuk menjadi satu gerakan.
3. Kalau tablet tidak streaming, mouse kembali mengontrol tablet saja. Mengontrol Mac tanpa streaming
   (tablet hanya sebagai "jembatan") **tidak** termasuk plan ini, tapi bisa jadi langkah berikutnya karena
   jalurnya sama.
4. Alternatif paling sederhana tanpa root: pasangkan mouse langsung ke Mac. Satu kursor dan seluruh Mac
   bisa dikontrol, tapi mouse tidak lewat tablet sama sekali.
