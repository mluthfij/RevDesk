## Download

| File | For |
|---|---|
| `RevDesk-macOS-*.dmg` | Apple Silicon Macs (`arm64`, M1 or later) running macOS 14 or later. Drag `RevDesk.app` into **Applications**. |
| `RevDesk-macOS-*.zip` | Portable archive of `RevDesk.app` for Apple Silicon Macs (macOS 14 or later). |
| `RevDesk-Windows-x64-Setup-*.exe` | Windows 10 21H2 (`19044`) or later, including Windows 11 (**x64**). Installs the RevDesk desktop host. |
| `RevDesk-Windows-x64-*.zip` | Portable Windows host (x64, self-contained .NET runtime); extract and run `RevDesk.exe`. |
| `RevDesk-Android-*.apk` | Android 6.0 (API 23) or later tablets and phones (pure Java/DEX: `arm64-v8a`, `armeabi-v7a`, `x86`, `x86_64`). Landscape UI. |
| `RevDesk-iOS-*-unsigned.ipa` | iPhone and iPad running iOS/iPadOS 17 or later (unsigned IPA). Sideload via AltStore/SideStore/Sideloadly, or build and sign `ios-app/TabMon.xcodeproj` in Xcode with your Apple Developer team. |
| `revdesk-inputd` | Optional for rooted `armeabi-v7a` Android 6.0+ tablets (built for SM-T285). Enables full Mac control with a Bluetooth keyboard and mouse. |
| `SHA256SUMS.txt` | SHA-256 checksums for verifying downloads. |

**Mac:** Open `RevDesk-macOS-*.dmg` and drag `RevDesk.app` into **Applications** (or extract the ZIP). The app is not yet notarized by Apple, so on first launch open System Settings → Privacy & Security and click **Open Anyway**. Enable **Screen Recording** and **Accessibility** (quit and reopen `RevDesk.app` once after enabling Accessibility so macOS applies it). Intel Macs (`x86_64`) are not currently built.

**Windows:** Run `RevDesk-Windows-x64-Setup-*.exe` and open RevDesk Host from the Start Menu. The installer is not digitally signed, so Windows SmartScreen may show a warning. Cursor, touch, keyboard, Windows gestures, extended display capture (creating a virtual monitor requires an IddCx driver such as MttVDD or Parsec VDD), system audio loopback, and tablet microphone routing (via a virtual audio cable such as VB-CABLE) are supported. Camera and File & Terminal are not yet available.

**Android:** Install `RevDesk-Android-*.apk` with `adb install -r RevDesk-Android-*.apk` or open it on the device. The app opens to a minimal Pair & Clients hub (auto-connect is off by default; turn it on in Clients if desired) with host status badges, rename/remove controls, a sidebar context menu, and a separate Settings tab. Signed with the RevDesk release key; uninstall any self-signed build first.

**iOS / iPadOS:** `RevDesk-iOS-*-unsigned.ipa` is unsigned and must be signed with your Apple ID / Developer team before installation (via AltStore, SideStore, Sideloadly, or by building `ios-app/TabMon.xcodeproj` in Xcode). Supports Bonjour `_revdesk._tcp` discovery (via `dnssd`), QR pairing, LAN/VPN/WSS/USB-loopback routes, H.264 VideoToolbox decoding, touch/trackpad/Apple Pencil, hardware keyboard with optional Ctrl/Cmd swap, MacKeyRow sticky modifiers, audio/mic/camera, clipboard sync, and paginated File & Terminal with split panes and multi-window tabs. On first launch on a free Apple Developer profile, trust your certificate in Settings → General → VPN & Device Management, then allow Local Network access.

## Changes
