# Desain Mode Kabel USB (`adb reverse`) — Sub-proyek 1

**Tanggal:** 2026-12-24  
**Status:** Disetujui dan diimplementasikan  
**Cakupan:** Menambahkan koneksi kabel USB tanpa mengubah perilaku mode `LAN`, `Remote/VPN`, `Cloudflare Tunnel (WSS)`, atau QR lama.

## 1. Tujuan & Batasan

- Menyediakan koneksi layar kedua penuh (`1280×800@60`, audio, sentuh, keyboard virtual) saat tidak ada Wi-Fi/router atau saat menginginkan latensi terendah bebas gangguan 2.4 GHz / AWDL.
- Mempertahankan protokol v1 eksisting, autentikasi **HMAC-SHA256 PIN**, `AuthRateLimiter`, dan batas 1 tablet aktif.
- Tidak mengubah fungsi koneksi sebelumnya:
  - `RemotePolicy.forMode(remote: false)` tetap `96 KB` inflight / `4 dtk` timeout untuk LAN.
  - `RemotePolicy.forMode(remote: true)` tetap `192 KB` inflight / `12 dtk` timeout untuk VPN/WSS.
  - Listener Bonjour, TCP LAN, UDP, dan WebSocket loopback `127.0.0.1:47911` tidak berubah.
  - QR mode `lan`, `remote`, dan `wss` tidak berubah.

## 2. Arsitektur

```text
SM-T285 (RevDesk APK)                           MacBook (RevDesk.app / revdesk-host)
  └─ 127.0.0.1:47910 (TCP v1) ── USB/adb ──►     └─ ControlServer :47910 (NWListener)
                                                    └─ UsbBridgeManager (adb reverse)
```

- `UsbBridgeManager` (sepola dengan `CloudflareTunnelManager`) mencari `adb` dari `$ANDROID_HOME`, `$ANDROID_SDK_ROOT`, `~/Library/Android/sdk/platform-tools/adb`, `/opt/homebrew/bin/adb`, `/usr/local/bin/adb`, dan `PATH`.
- Polling tiap `3 dtk` di background queue:
  1. `adb devices -l` → parser murni `UsbConfig.parseAdbDevices` & `UsbConfig.selectDevice`.
  2. Jika tepat 1 perangkat online, gunakan itu. Jika >1 perangkat online, pilih otomatis hanya bila tepat 1 perangkat ber-model `SM_T285`/`SM-T285`; selain itu laporkan `multipleDevices` (atau pakai `--usb-serial`).
  3. Verifikasi `adb -s <serial> reverse --list`; bila mapping `tcp:<port> tcp:<port>` belum ada, jalankan `adb -s <serial> reverse tcp:<port> tcp:<port>`.
  4. Saat berhenti, jalankan `adb -s <serial> reverse --remove tcp:<port>` dengan timeout singkat (`1,5 dtk`) agar shutdown tidak pernah menggantung.
- `ControlServer` menerapkan `RemotePolicy.forLoopbackTcp()` (`256 KB` video inflight, `272 KB` audio inflight, timeout `4 dtk`, rate limit `5/30 dtk`) hanya untuk klien non-WebSocket dari alamat loopback (`127.0.0.1` / `::1`).

## 3. Antarmuka & QR

- **Mac `RevDesk.app`:**
  - Switch **Kabel USB (adb reverse)** (default mati, tersimpan di `UserDefaults`, hanya bisa diubah saat host berhenti).
  - Baris status **USB** saat mode USB aktif (`Menunggu kabel USB tablet…`, `Izinkan USB debugging di tablet`, `Lebih dari 1 perangkat adb`, `Siap · SM-T285 (127.0.0.1:47910)`, atau error).
  - Segmen QR **`USB`** muncul saat `usbState == .ready` (`revdesk://connect?mode=usb&host=127.0.0.1&port=<port>&secret=<pin>`).
- **Mac CLI (`revdesk-host`):** flag `--usb` dan `--usb-serial <serial>`.
- **Android (`SM-T285`):**
  - Tombol cepat **Kabel USB** di sebelah **Scan QR** mengisi `127.0.0.1`, port `47910`, `remote = false`, `TCP`, `60 fps`, lalu memfokuskan kolom PIN.
  - Parser `QrPayload.MODE_USB` menerima host loopback saja dan memvalidasi PIN/secret seperti mode LAN.
  - `syncEndpointMode` mengunci transport ke `TCP` (menonaktifkan radio `UDP`) untuk host loopback non-WebSocket dan menampilkan catatan `Kabel USB: TCP langsung lewat adb reverse`.

## 4. Verifikasi

- Unit test Swift (`UsbCableTests`): `isLoopbackHost`, isolasi `RemotePolicy` (`lan`, `remote`, `loopback`), `QrPayload.Mode.usb`, `UsbConfig.parseAdbDevices`, `selectDevice`, dan `hasReverseMapping`.
- Unit test Java (`QrPayloadTest`): decode `mode=usb` dan penolakan host non-loopback untuk `mode=usb`.
- Uji live SM-T285 (menunggu kabel USB dicolok kembali): pemasangan/pencabutan `adb reverse`, streaming `1280×800@60` + audio + sentuh, dan cabut-colok kabel.

## 5. Tindak Lanjut (Sub-proyek 2)

- Mode **Bluetooth (Trackpad + Keyboard + Auto-pairing saja, tanpa video)** dirancang sebagai spec terpisah setelah mode USB ini terverifikasi.
