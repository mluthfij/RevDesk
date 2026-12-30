# TabMon untuk Windows (host PC) — Implementation Plan

> **Status:** draf rencana, belum dieksekusi. Keputusan yang masih terbuka ada di bagian *Keputusan untuk pengguna*.

**Goal:** Host TabMon native untuk PC Windows 10/11 (x64, ARM64 menyusul), setara fungsinya dengan `mac-host/`: tablet Android (SM-T285, MatePad) dan iPad menjadi layar kedua (extend/mirror) PC lewat Wi-Fi, dengan kontrol sentuh, audio, mic, kamera, clipboard, serta File & Terminal. **Klien Android dan iOS tidak diubah**: host Windows bicara protokol v1 yang sama byte demi byte, jadi APK yang sudah terpasang langsung bisa tersambung ke PC.

**Architecture:** Dua bagian di folder baru `windows-host/`:

1. **`TabMonDisplay` (driver)** — Indirect Display Driver (IddCx, UMDF, C++) yang membuat monitor virtual "TabMon <tablet>" dengan resolusi/refresh yang diminta tablet. Ini pengganti `CGVirtualDisplay`. Windows tidak punya API user-mode untuk membuat monitor virtual, jadi driver ini wajib untuk mode *extend*.
2. **`TabMon.exe` (app tray + CLI)** — .NET 10 LTS (C#), ikon di system tray seperti menu bar app Mac. Pipeline: Desktop Duplication (DXGI) pada monitor virtual → konversi BGRA→NV12 di GPU (D3D11 VideoProcessor) → encoder H.264 hardware lewat Media Foundation (NVENC / Intel QSV / AMD AMF sebagai MFT) → `UdpVideoSender`/TCP fallback yang sama dengan Mac.

**Tech Stack:** .NET 10 LTS + C# 14, WinForms (`NotifyIcon` + popover sederhana) atau WinUI 3 untuk UI, `Vortice.Windows` (binding DXGI/D3D11/Media Foundation), `CsWin32` untuk P/Invoke (SendInput, ConPTY, DnsService, hooks). Driver: C++20 + WDK + IddCx 1.4+, berbasis Microsoft *IddSampleDriver*. Test: xUnit. CI: `windows-latest` GitHub runner.

---

## Peta Mac → Windows

| Mac (`mac-host/Sources/...`) | Windows | Catatan / risiko |
|---|---|---|
| `TabMonCore/Protocol.swift`, `RemoteProtocol`, `DevicePairing`, `QrPayload`, `ClipboardProtocol`, `MicFrameCodec`, `ImaAdpcmCodec`, `H264SpsRewriter`, `AnnexBConverter`, `VideoPacer`, `TunnelConfig`, `AddressClassifier` | **Port ke C#** di `TabMon.Core` (pustaka murni, tanpa Win32) | ~3.700 baris. Kunci keberhasilan: **test vector golden** yang sama dipakai Swift, Java, dan C# (lihat Fase 0) |
| `VirtualDisplayManager` + `TMVirtualDisplay.m` (CGVirtualDisplay, privat) | Driver IddCx `TabMonDisplay` + IPC (IOCTL / named pipe) untuk "tambah/hapus monitor 1280×800@60" | **Risiko terbesar**: tanda tangan driver (lihat Keputusan #1) |
| `ScreenCaptureService` (ScreenCaptureKit, NV12, kursor) | `IDXGIOutputDuplication` pada output monitor virtual; kursor digambar sendiri dari `GetFramePointerShape` | Alternatif: `Windows.Graphics.Capture` (lebih modern, tapi ada border kuning di Win10 dan latensi sedikit lebih tinggi) |
| `VideoEncoder` (VideoToolbox, Constrained Baseline, low-latency, tanpa B-frame, 1 ref) | Media Foundation H.264 MFT hardware: `CODECAPI_AVLowLatencyMode`, `eAVEncH264VProfile_ConstrainedBase`, `AVEncMPVGOPSize`, CBR, input texture D3D11 (zero-copy) | Fallback software MFT (lambat) bila tidak ada GPU encoder. `EncoderSelfTest` diport |
| `UdpVideoSender`, `ControlServer`, `HostSession` | `Socket` UDP/TCP .NET, `TCP_NODELAY`, DSCP EF via `qWAVE` (`QOSAddSocketToFlow`) | DSCP di Windows butuh qWAVE/Group Policy; tanpa itu tetap jalan |
| Bonjour (`NetService` `_tabmon._tcp`) | `DnsServiceRegister` (Windows 10 1809+, native, tanpa Bonjour for Windows) | Fallback: responder mDNS kecil buatan sendiri |
| `InputInjector` (CGEvent, Accessibility) | `SendInput` dengan `MOUSEEVENTF_ABSOLUTE \| MOUSEEVENTF_VIRTUALDESK`, koordinat dipetakan ke rect monitor virtual; scroll `MOUSEEVENTF_WHEEL/HWHEEL`; teks `KEYEVENTF_UNICODE` | Tidak bisa menginjeksi ke jendela admin (UIPI) kecuali app jalan elevated. Tanpa dialog izin seperti Accessibility |
| `DockSwipeEvents` (Mission Control / Spaces) | Swipe 3 jari → `Win+Tab`, `Win+Ctrl+←/→` (virtual desktop), `Win+D` | Pemetaan gestur, bukan event setara |
| `LocalInputLock` (kunci keyboard/trackpad Mac) | Low-level hook `WH_KEYBOARD_LL` + `WH_MOUSE_LL` yang menelan input lokal, kecuali event bertanda `dwExtraInfo` milik TabMon | Ctrl+Alt+Del tidak bisa ditahan (memang baik) |
| `AudioEncoder` (ScreenCaptureKit audio → IMA-ADPCM) | WASAPI loopback (`AUDCLNT_STREAMFLAGS_LOOPBACK`) → resample → `ImaAdpcmCodec` (C#) | Mudah |
| `MicFeedPlayer` + driver `TabMonMic` | Perlu **virtual audio input device**. Opsi: (a) tulis driver audio (berat, butuh tanda tangan), (b) dukung VB-CABLE bila terpasang, (c) tunda | Rekomendasi: (b) lalu tunda (a) |
| `VirtualCameraSink` + DAL / Camera Extension | **`MFCreateVirtualCamera`** (Windows 11 22H2+): kamera virtual sistem, tanpa driver, muncul di Zoom/Teams/Chrome/Discord | Lebih baik daripada Mac. Windows 10: tidak didukung |
| `TabletClipboard` | `Clipboard` Win32 / `AddClipboardFormatListener` | Mudah |
| `RemoteFiles` + `RemoteTerminal` + `TabMonPty` (zsh pty) | `%USERPROFILE%` + **ConPTY** (`CreatePseudoConsole`) menjalankan PowerShell/`cmd`/WSL | Emulator di tablet sudah VT; ConPTY mengeluarkan VT, jadi cocok. Tema iTerm2 → tema Windows Terminal (`settings.json`) |
| `CloudflareTunnelManager`, `RemoteAccessService` | Sama: jalankan `cloudflared.exe`; WSS relay tidak berubah | Mudah |
| `UsbBridgeManager` (`adb reverse`) | Sama, `adb.exe` | Mudah |
| `SpaceSlideDetector`, auto-mirror, kebalikan mirror | Tidak perlu. Mirror di Windows: `SetDisplayConfig` dengan `SDC_TOPOLOGY_CLONE`, atau tidak membuat monitor virtual dan langsung men-capture monitor utama (diskalakan) | Mode mirror bahkan bisa jalan **tanpa driver** |
| `TabMonApp` (menu bar, popover, QR, Log) | Tray app: PIN, alamat, QR (pustaka `QRCoder`), toggle layanan, jendela Log, start saat login (`HKCU\...\Run`) | |
| Keychain (rahasia pairing) | DPAPI (`ProtectedData`, scope CurrentUser) | |

## Fase

### Fase 0 — Fondasi bersama (1–2 hari)
- [ ] Ekstrak **test vector golden** dari `TabMonCoreTests` dan `ProtocolAndReassemblerTest.java` ke `testdata/protocol/*.json|bin` (HELLO, CHALLENGE/AUTH_PROOF HMAC dengan PIN tetap, VIDEO_CONFIG, fragmen UDP, ADPCM, QR payload, pairing, clipboard, remote). Swift dan Java ikut membaca file yang sama → tiga implementasi dijaga oleh satu sumber.
- [ ] Kerangka `windows-host/` (solution `TabMon.sln`: `TabMon.Core`, `TabMon.Host`, `TabMon.App`, `TabMon.Core.Tests`, `driver/TabMonDisplay`).
- [ ] Job CI `windows` di `.github/workflows/ci.yml`: `dotnet test` + `dotnet publish`.

### Fase 1 — MVP mirror tanpa driver (≈1 minggu) — *tonggak pertama yang bisa dicoba di tablet*
- [ ] Port `TabMon.Core` (Protocol, DevicePairing, VideoPacer, SpsRewriter, AnnexB) + semua test vector lulus.
- [ ] `ControlServer` + `HostSession`: HELLO → PIN HMAC → VIDEO_CONFIG → PING/PONG → REQUEST_IDR → DISCONNECT.
- [ ] Capture monitor **utama** dengan Desktop Duplication, skala ke ukuran tablet di VideoProcessor, encode MF H.264, kirim UDP 1200 B + fallback TCP.
- [ ] Logika "kirim ulang frame terakhir saat layar diam" (penting untuk decoder SM-T285).
- [ ] CLI `tabmon-host.exe` dengan `--pin`, `--port`, `--test-pattern` (padanan CLI Mac) + Bonjour lewat `DnsServiceRegister`.
- [ ] **Uji:** SM-T285 / emulator API 37 tersambung lewat IP manual dan Bonjour, `--test-pattern` tampil, HUD menunjukkan fps/RTT.

### Fase 2 — Kontrol sentuh & keyboard (3–4 hari)
- [ ] `InputInjector`: pointer absolut, scroll, klik kanan, drag, relatif (trackpad), teks Unicode, tombol khusus, hardware key (peta keycode Android/iOS → VK).
- [ ] Swipe 3 jari → Task View / virtual desktop. `SHOW_KEYBOARD` saat fokus di kontrol teks (UI Automation `FocusChanged`).
- [ ] `LocalInputLock` dengan hook LL.

### Fase 3 — Monitor virtual (extend) (1–2 minggu, paling berisiko)
- [ ] Driver `TabMonDisplay` dari *IddSampleDriver*: EDID buatan, daftar mode dinamis (1280×800@60, resolusi iPad, HiDPI), tambah/hapus monitor via IOCTL dari `TabMon.exe`.
- [ ] Installer driver (`pnputil /add-driver`, `devcon`-like via SetupAPI) dari app, dengan elevasi UAC sekali.
- [ ] Capture langsung dari swap chain driver (frame sudah ada di GPU) **atau** Desktop Duplication pada output virtual — mulai dari yang kedua, lebih sederhana.
- [ ] Nama monitor dari `HelloIdentity` ("TabMon SM-T285", "TabMon iPad").
- [ ] **Uji:** monitor baru muncul di Settings → Display, jendela bisa diseret ke tablet, lepas sambungan → monitor hilang dan jendela kembali.

### Fase 4 — Tray app (3–4 hari)
- [ ] Ikon tray, popover: toggle TabMon, PIN + custom PIN, alamat, QR (LAN/VPN/WSS), toggle sentuh/HiDPI/mirror/start otomatis, jendela Log.
- [ ] Pairing tersimpan (DPAPI) → tidak perlu PIN lagi.
- [ ] Aturan Windows Firewall dibuat saat instalasi (UDP/TCP 47910, profil Private) — padanan izin Local Network Mac.

### Fase 5 — Audio, clipboard, File & Terminal (1 minggu)
- [ ] WASAPI loopback → IMA-ADPCM (UDP + `TCP_AUDIO_FRAME`).
- [ ] Clipboard dua arah sesuai `ClipboardProtocol`.
- [ ] File browser `%USERPROFILE%` + ConPTY (PowerShell default, pilihan `cmd`/WSL), split pane jalan karena logikanya di tablet.

### Fase 6 — Kamera & mic tablet (1 minggu)
- [ ] `MFCreateVirtualCamera` + media source custom yang memberi frame H.264-decoded dari `CAMERA_FRAME` (Windows 11).
- [ ] Mic: deteksi VB-CABLE dan putar `MIC_FRAME` ke sana; driver audio sendiri ditunda.

### Fase 7 — Rilis
- [ ] Installer MSIX atau Inno Setup (app + driver + aturan firewall), `TabMon-Windows-<version>.zip|exe` ditambahkan ke workflow Release dan `SHA256SUMS.txt`.
- [ ] README: bagian "Windows host", permission/firewall, tabel Known limitations.

## Keputusan untuk pengguna

1. **Tanda tangan driver (paling penting).** Windows 10/11 x64 hanya memuat driver yang ditandatangani Microsoft (attestation signing lewat Partner Center, butuh **sertifikat EV code signing** ≈ US$250–400/tahun). Alternatif tanpa biaya: *test signing mode* (`bcdedit /set testsigning on`, watermark di desktop, Secure Boot harus mati) — cukup untuk pemakaian pribadi. Atau fase awal pakai driver virtual display open-source yang sudah ditandatangani (mis. proyek *Virtual Display Driver* turunan IddSampleDriver) dan kendalikan dari TabMon.
2. **Bahasa:** rekomendasi **C#/.NET 10 LTS** (UI tray cepat, interop D3D/MF lewat Vortice, mudah di CI). Alternatif Rust (`windows` crate) bila ingin satu binary kecil tanpa runtime; C++ hanya untuk driver.
3. **Versi Windows minimum:** Windows 10 21H2+ untuk inti; kamera virtual hanya Windows 11 22H2+.
4. **Platform:** x64 dulu; ARM64 (Snapdragon X) setelah MVP — encoder MF tersedia, driver perlu build ARM64.
5. **Mesin uji:** perlu PC Windows fisik dengan GPU (NVIDIA/Intel/AMD). VM (Parallels/UTM di Mac) cukup untuk Fase 0–2, tapi encoder hardware dan driver IddCx sebaiknya diuji di mesin asli.

## Perkiraan total
≈ 5–7 minggu kerja untuk paritas penuh; **MVP mirror + sentuh (Fase 0–2) ≈ 2 minggu** dan sudah berguna tanpa driver.
