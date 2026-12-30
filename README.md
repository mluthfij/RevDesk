# RevDesk: the SM-T285 as a second MacBook screen over Wi-Fi

[![CI](https://github.com/mluthfij/SecondMonitorSM-T285/actions/workflows/ci.yml/badge.svg)](https://github.com/mluthfij/SecondMonitorSM-T285/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/mluthfij/SecondMonitorSM-T285)](https://github.com/mluthfij/SecondMonitorSM-T285/releases/latest)

RevDesk turns a Samsung Galaxy Tab A 7.0 (SM-T285, LineageOS 14.1 / Android 7.1.2) into a
**second screen (extended display)** for a MacBook Pro M1 Pro, entirely over Wi-Fi. The USB cable
is only needed once, to install the APK.

The project has two parts:

| Part | Contents |
|---|---|
| `mac-host/` | The macOS menu bar app `RevDesk.app` (no Terminal window) + the Swift CLI `revdesk-host`: virtual display, ScreenCaptureKit, VideoToolbox H.264 encoder, Bonjour/TCP server, UDP sender |
| `android-app/` | A lightweight Java APK (~324 KB; it bundles only `zxing-core-3.5.4.jar`, offline, for QR scanning — no Google Play Services): discovery, TCP/WSS control (RFC 6455), UDP receiver, MediaCodec decoder to a SurfaceView, IMA-ADPCM audio (`AudioTrack`), touch gesture recogniser & local pinch zoom, rear-camera QR scanner, USB cable quick button, saved hosts & Remote/Tunnel mode |

The tablet's touch screen can also **control the Mac**: tap to click, slide to drag, hold to
right-click, and use two fingers to scroll. See [Touch control](#touch-control).

## Download

Get the latest version from the [Releases](https://github.com/mluthfij/SecondMonitorSM-T285/releases/latest) page:

| File | For |
|---|---|
| `RevDesk-macOS-<version>.dmg` | Apple Silicon Macs (`arm64`): drag-to-Applications installer containing `RevDesk.app` |
| `RevDesk-macOS-<version>.zip` | Apple Silicon Macs (`arm64`): portable archive of `RevDesk.app` |
| `RevDesk-Windows-x64-Setup-<version>.exe` | Windows 10 21H2+ / Windows 11 (`x64`): Inno Setup desktop host installer |
| `RevDesk-Windows-x64-<version>.zip` | Windows 10 21H2+ / Windows 11 (`x64`): portable self-contained host (`RevDesk.exe`, `tabmon-host.exe`) |
| `RevDesk-Android-<version>.apk` | Android 6.0+ tablets and phones (universal pure-DEX APK) |
| `revdesk-inputd` | Optional, rooted `armeabi-v7a` tablets: see [Bluetooth mouse & keyboard](#bluetooth-mouse--keyboard-paired-to-the-tablet) |
| `SHA256SUMS.txt` | Download checksums |

- **Mac:** open `RevDesk-macOS-<version>.dmg` and drag `RevDesk.app` into **Applications** (or unzip `RevDesk-macOS-<version>.zip`). The app is not notarised by Apple yet,
  so macOS refuses it the first time it is opened. Open System Settings → Privacy & Security, then click
  **Open Anyway**. The macOS permissions (see [macOS permissions](#macos-permissions-once)) must be granted again every
  time a new version is installed if release builds are not signed with a Developer ID yet. After enabling **Accessibility**, quit and reopen `RevDesk.app` once so macOS applies it.
- **Windows:** run `RevDesk-Windows-x64-Setup-<version>.exe` (no separate .NET install needed) and launch **RevDesk Host** from the Start Menu, or extract the portable ZIP and run `RevDesk.exe`. The installer is not digitally signed yet, so SmartScreen may show a warning.
- **Android:** `adb install -r RevDesk-Android-<version>.apk`, or open the APK file on the device. Release APKs
  are signed with the RevDesk release key. If the device still has an APK you built yourself, uninstall
  that app first, because the signatures differ.
- To build from source yourself, follow steps 1 and 2 below.

## Supported devices

| Role | Platform | Minimum OS & architecture | Tested / notes |
|---|---|---|---|
| Host | **macOS** (`RevDesk.app`, `revdesk-host`) | macOS **14.0 (Sonoma)** or later, **Apple Silicon (`arm64`: M1/M2/M3/M4)** | Tested on MacBook Pro M1 Pro. Native virtual display (`CGVirtualDisplay`), audio, mic driver, File & Terminal, clipboard. Intel (`x86_64`) builds are not provided. |
| Host | **Windows** (`RevDesk.exe`, `tabmon-host.exe`) | **Windows 10 21H2** (build `19044`) or later, including **Windows 11**, **64-bit `x64`** | Self-contained .NET 10 runtime; requires a D3D11/Desktop Duplication GPU and Media Foundation H.264 encoder. Supports cursor, touch, keyboard, Windows gestures, extended display capture, system audio loopback, tablet mic routing, and tablet clipboard. Creating a virtual monitor without a physical display/dummy plug requires an IddCx driver (e.g. MttVDD / Parsec VDD); exposing the tablet mic to Zoom/Discord/OBS requires a virtual audio cable (e.g. VB-CABLE). Camera and File & Terminal are not yet available. `x86` and Windows `ARM64` are not provided. |
| Client | **Android** (`RevDesk-Android-*.apk`) | **Android 6.0 (API 23)** or later (`targetSdk 35`); pure Java/DEX (`arm64-v8a`, `armeabi-v7a`, `x86`, `x86_64`) | Tested on **Samsung Galaxy Tab A 7.0 (SM-T285, LineageOS 14.1 / Android 7.1.2)** and **Huawei MatePad (`BTK-W09`)**. Works on Android tablets and phones (including HarmonyOS/LineageOS devices with APK support) with a hardware H.264 `MediaCodec` decoder recommended. UI is locked to landscape (`sensorLandscape`); stacks cards vertically on narrower landscape screens. Can pair with up to 8 hosts and save 10 manual addresses (one active stream at a time). |
| Optional daemon | **`revdesk-inputd`** | Rooted Android **6.0+ (API 23)**, **`armeabi-v7a`** (32-bit ARM) | Built for the SM-T285 with NDK `armv7a-linux-androideabi23-clang`. Enables grabbing Bluetooth mice/keyboards via `/dev/uhid` for full Mac control. |

Not currently shipped in releases: Intel macOS, Windows 32-bit/ARM64, and iOS/iPadOS.

## How it works

```text
Mac                                                         SM-T285
CGVirtualDisplay "RevDesk SM-T285" 1280x800@60               NsdManager (Bonjour) / manual IP
  └─ ScreenCaptureKit (NV12, BT.601, with cursor)           ControlClient (TCP_NODELAY, PIN HMAC, PING 1 s)
      └─ VideoToolbox H.264 (Constrained Baseline,           UdpVideoReceiver (no jitter buffer)
         low-latency RC, no B-frames, 1 ref frame)             └─ FrameReassembler (zero allocations per packet)
          └─ UDP 1200 B, DSCP EF  ── Wi-Fi ──►                    └─ MediaCodec HW (OMX.sprd.h264.decoder)
             (TCP if UDP is blocked)                                  └─ SurfaceView, renders only the newest frame
```

- Control goes over TCP: PIN pairing, configuration, keyframe requests, PING/RTT, and clean disconnects. Video goes over UDP. If UDP does not reach the tablet, the tablet switches to TCP by itself after 3 seconds.
- Lost packets are not waited for. Broken frames are dropped, the tablet asks for a keyframe, and the picture recovers at the next keyframe.
- The SM-T285's decoder only outputs a frame once the next frame arrives. That is why, as soon as the Mac's screen stops changing, the host resends the last frame right away, so the last keystroke or cursor position is not held back on the tablet. The measurements are in [Diagnostics](#diagnostics).
- When a Space slides on the laptop screen (3-finger swipe or Ctrl+←/→), ScreenCaptureKit sometimes draws the laptop windows passing by as black blocks on the RevDesk screen. Leftover blocks can even stay for a few seconds afterwards. The host recognises the slide from the macOS window list. While a Space is sliding, frames are held back and the tablet keeps showing the last clean picture. Afterwards, ScreenCaptureKit is forced to redraw the whole screen.
- Touches are recognised on the tablet, then sent over the same TCP connection as mouse and scroll commands (positions relative to the screen). The host turns them into macOS mouse events on the "RevDesk SM-T285" display.

### Latency: target and measurements

The initial target was ~25–60 ms *motion-to-photon*. The measurements on 2026-12-24 used the synthetic test pattern and the TCP transport, because the Local Network permission had not been granted yet:

| Stage | Measured |
|---|---|
| Encoding on the Mac (1280x800@60) | ~10–11 ms per frame |
| Tablet decoder, continuous motion at 60 fps | ~44–49 ms from queueing to output. One frame is held until the next one arrives, and the decoder works close to its limit at 1280x800@60 |
| Tablet decoder, a single change on a still screen | ~20–40 ms after the frame arrives (before the fix: ~106 ms) |
| 2.4 GHz Wi-Fi RTT while the Mac's AWDL is active | 6–118 ms, with occasional stalls of up to ~200 ms |

The SM-T285's decoder alone already takes about 45 ms. So a realistic total *glass-to-glass*
latency is roughly **70–110 ms**, depending on Wi-Fi conditions. The exact figure has to be measured with
the stopwatch test in the [checklist](#verification-checklist-on-the-sm-t285). The biggest factor on
your side is how clean the Wi-Fi is: see [Wi-Fi tuning](#wi-fi-tuning).

## Requirements

- **Mac:** Apple Silicon, macOS 27, Swift 6 (Xcode or the Command Line Tools).
- **Android SDK** in `~/Library/Android/sdk` (or `ANDROID_HOME`), with:
  - `platforms/android-35`, `build-tools/34.0.0` and `platform-tools`;
  - `cmdline-tools/latest`, because the D8 9.x inside it is used to build the dex;
  - the JDK from Android Studio (JBR), or `JAVA_HOME`. Gradle is not needed.
- **Tablet:** an SM-T285 with USB debugging on, only for the first install.
- The Mac and the tablet are on the **same Wi-Fi**, and the router does not use *AP/client isolation*.

## 1. Run the host on the Mac

### Main way: the `RevDesk.app` menu bar app (no Terminal)

```bash
bash mac-host/build-app.sh
bash mac-host/build-dmg.sh                        # creates mac-host/build/RevDesk-macOS-<version>.dmg
cp -R mac-host/build/RevDesk.app /Applications/   # optional
open mac-host/build/RevDesk.app                   # or open RevDesk from Applications/Spotlight
```

- The **RevDesk** icon appears at the top right of the menu bar (no Dock icon and no Terminal window).
- Click the icon → turn on the **RevDesk** switch to start the host, view/copy the **6-digit PIN** and the Mac's address, click the **QR** icon next to the PIN to show the pairing QR code (`LAN`, `VPN`, or `WSS`, matching the active transport), set touch control / HiDPI / start automatically, or open the **Log** window when needed.
- Use **Pairing Key…** if you want a temporarily fixed PIN (kept only in memory, never written to disk).
- The `build-app.sh` script automatically uses a local **Apple Development** certificate if one is available (so that macOS remembers the Screen Recording, Local Network, and Accessibility permissions across rebuilds).

### Alternative: the `revdesk-host` CLI in Terminal

```bash
cd mac-host
swift build -c release
.build/release/revdesk-host
```

The Terminal shows the Mac's IP, the port (default `47910`), the Bonjour name `RevDesk @ <Mac name>`, and
a **6-digit PIN** that is random on every start. Use `--pin 123456` if you want a fixed PIN. To stop,
press Ctrl+C: the virtual display is released and windows go back to the MacBook screen. The full list of options is in
`revdesk-host --help`.

### macOS permissions (once)

1. **Screen Recording** for the terminal app that runs the host (Terminal, iTerm, and so on). Open System Settings → Privacy & Security → Screen & System Audio Recording, turn the app on, then reopen the terminal.
2. **Local Network** for the same terminal app, in System Settings → Privacy & Security → Local Network.
   - Without this permission, macOS blocks UDP video to the tablet. The host log then contains `No route to host` together with a warning that lists the steps.
   - The tablet keeps working over TCP, but TCP stutters more easily when the Wi-Fi loses packets.
3. **How to use the "RevDesk SM-T285" display.** macOS keeps every new display switched off until a mode is chosen.
   - **Default: automatic mirroring.** As soon as the tablet connects, the host makes the tablet a copy of the Mac's screen (the Mac's resolution is not changed), without waiting for a choice in Control Center. The **Mirror Mac screen when connected** switch in the RevDesk menu controls this (on by default; CLI: `--mirror`). Extend can still be chosen at any time through Control Center → Screen Mirroring or System Settings → Displays. If macOS refuses automatic mirroring within 20 seconds, the host goes back to waiting for a choice as described below.
   - With that switch off, macOS asks for the mode as usual:
   - **Extend:** the tablet becomes an extra display with its own desktop. This is the usual way to use it.
   - **Share entire screen (mirror):** the tablet shows a copy of the whole Mac screen. The Mac stays at its own resolution. Because the screens have different shapes, the Mac's picture is stretched slightly to fill the tablet without black bars: a 1512×982 screen appears about 4% wider.
     - macOS itself makes the tablet the mirror source, so the Mac drops to 1280×800.
     - The host reverses that mirror about 2 seconds after it is chosen, so that the tablet follows the Mac.
   - If the choice does not appear, open System Settings → Displays, select "RevDesk SM-T285", and choose how to use it there.
   - macOS gives the virtual display a new identity every time the host starts, so this question comes back on every start.
4. **Accessibility**, for touch control, also for the same terminal app: System Settings → Privacy & Security → Accessibility.
   - When a tablet that asks for touch control connects for the first time, macOS shows this permission request by itself.
   - The host checks the permission every second, so touch usually works as soon as it is granted, without reconnecting. If it still does not, restart the host.
   - Without this permission, the tablet still shows the screen, and the HUD shows `touch: waiting for Accessibility permission on the Mac`.
   - Don't need touch control? Run the host with `--no-input`, and this permission is not requested.

## 2. Install the APK on the tablet

```bash
bash android-app/build.sh          # produces android-app/build/RevDesk-SM-T285.apk
adb install -r android-app/build/RevDesk-SM-T285.apk
```

The APK is signed with the local debug keystore (`~/.android/debug.keystore`, created automatically if
it does not exist). The offline QR scanner dependency is pinned at `android-app/libs/zxing-core-3.5.4.jar`
(Maven Central, SHA-256 `71de5d89341b5fcf5dd89da7f44e84d825d0e084cdf3ec77c9abe26b0f0ceb13`).
Once it is installed, the USB cable can be unplugged.

## 3. Connecting

1. Open **RevDesk** on the tablet. The quickest way: click the **QR** icon in the Mac's `RevDesk.app` popover (pick the `LAN`, `VPN`, or `WSS` tab when available), then tap **Scan QR** on the tablet and allow **Camera** access (only once). The mode, address, port, preset, and key are filled in and it connects automatically.
   - The manual way: a Mac running the host appears in the "Macs on this network" list; tap it to fill in the IP and port. If the router blocks mDNS, enter the IP and port by hand.
2. To connect manually, enter the **PIN** (or the tunnel/remote passphrase) from the Mac, then tap **Connect** or the Done key on the keyboard.
3. The available options:
   - the **UDP** transport (default, lowest latency) or **TCP** (fallback);
   - **15 / 30 / 60 fps** (60 fps recommended on a LAN; 15–30 fps in Remote/WAN mode);
   - bitrate **0.5 / 1 / 1.5 / 2.5 / 4 Mbps**;
   - **Remote mode (VPN / across networks)** — looser timeouts (12 s), a 30 fps / 1 Mbps / TCP / audio-off preset, and support for passphrases of 12–128 characters;
   - **Saved hosts** — tap **Save this host** to save a label + IP/hostname + port (the PIN/passphrase is never saved); long-press a row to delete it;
   - the **Automatic (hardware first)** decoder option;
   - **Touch the screen to control the Mac** (on by default).
   - **Play Mac audio on the tablet** (off by default; it can also be turned on/off live with the **Audio: On / Off** button in the 3-finger HUD).
4. While streaming:
   - the HUD and the **Disconnect** button appear with a **three-finger tap** when touch is on, or a **double tap** when touch is off;
   - the Back button also disconnects;
   - sending RevDesk to the background (Home, switching apps, screen off) **does not end the session**: the Mac stops
     sending video and audio, the connection stays logged in, and the virtual display on the Mac stays. When RevDesk is opened
     again, the Mac's screen shows up right away, without PIN verification or reconnecting;
   - meanwhile the **Connected to …** notification is shown: tap it to go back, or **Disconnect** to disconnect
     (Android 13+ shows it only if RevDesk's notifications are allowed in Settings; the session keeps running without it);
   - the session ends when RevDesk is **closed from Recents** (swipe its card away), through **Disconnect**, or with the Back button.

Settings are saved on the tablet, but **the PIN is never saved**: it only exists in memory while
the app is open.

**Reading the HUD:**

| Part | Meaning |
|---|---|
| `UDP`/`TCP` | The transport in use |
| `fps requested`, `Mbps` | The frame rate the tablet requested and the bitrate actually received |
| `RTT` | The PING round-trip time to the Mac |
| `decode … ms (tahan N)` | The average time from a frame entering the decoder to leaving it. N (`tahan`, held) = how many new frames went in while that frame was in the decoder (~3.5 is normal on the SM-T285 at 60 fps) |
| `display` (shown) | Frames per second actually rendered |
| `lost` | Gaps in the UDP packets. This is the Wi-Fi, not the app |
| `lewati` | Stale frames skipped in favour of the newest frame |
| `input full` | The decoder had no room to accept a frame. If it happens 3 times within 5 seconds, the app drops to 30 fps by itself and says so |
| `touch` | `on`; `waiting for Accessibility permission on the Mac`; `test mode` (host `--test-pattern`, touches are only written to the host log); `not supported by host` (an older host or `--no-input`); `off` (turned off on the tablet) |
| `audio` | `on` (IMA-ADPCM 48 kHz stereo); `off` (turned off on the tablet); `not supported by host` (an older host, `--test-pattern`, or the *Mac audio to tablet* service is turned off on the Mac) |
| `mic` | `on` (the tablet mic is sent to RevDesk Mic); `waiting`; `permission denied`; `could not open`; `off` (the Mac does not request the mic) |

### Saved devices (no PIN after the first time)

- After the tablet signs in **once** with the PIN (typed or via QR scan), the Mac and the tablet both save the pairing. From then on the tablet connects **without a PIN**, and opening the app connects automatically to the last Mac (tick *Connect automatically…* in the **Paired Macs** section).
- Mac: the **SAVED DEVICES** section in the RevDesk menu lists each tablet: Online/Offline, the current or last connection (e.g. `USB · TCP`, `LAN · UDP`, `VPN`, `WSS`), the date it was saved, rename (pencil icon), and **Remove** (this also disconnects a running session). The *Save new devices automatically* switch decides whether a correct PIN saves the tablet right away. The data lives in `~/Library/Application Support/RevDesk/paired-devices.json` (mode 0600, at most 8 devices, shared by `RevDesk.app` and the CLI).
- Tablet: the **Paired Macs** section lists each Mac with its last connection type, a **Connect** button, and **Remove**. If the Mac has removed the tablet, the pairing on the tablet is deleted too and the tablet asks for the PIN again.
- **A changed Mac IP (DHCP) is not a problem:** the Mac announces its pairing ID over Bonjour (TXT `id`). **Connect** (and auto-connect) for a Mac last reached over the LAN looks for that Mac first, for up to 3 seconds, then connects to its current address. If it is not visible yet, the tablet tries the saved address; as soon as the Mac appears at another address (for example when RevDesk on the Mac has just been turned on), the tablet switches by itself. The same applies when the connection drops and the Mac comes back at a new address. Macs reached over USB, VPN, and WSS use the saved address directly. Older hosts without `id` are matched by their Bonjour name.
- So that the tablet can connect right after RevDesk on the Mac is reopened, turn on **Start automatically** in the RevDesk menu. Without it, the host only runs once the main switch is turned on.
- Security: the device key is derived on both sides from the PIN + the handshake nonce (HMAC-SHA256), so no new secret is sent over the network. It is as strong as the PIN/passphrase used for pairing. Older tablets/hosts keep using the PIN as usual.

### Services: screen, touch, sound, and the tablet's mic

The **SERVICES** section in the RevDesk menu shows each service with its requirements as chips: a green ✓ means ready, orange means action is needed (click the chip to open the right setting or install the driver).

| Service | Switch | Requirements |
|---|---|---|
| **Second screen** | the main switch at the top | Screen Recording (+ Local Network if blocked) |
| **Touch & keyboard control** | yes (change it while the host is off) | Accessibility |
| **Mac audio to tablet** | yes, live | Screen Recording. The tablet keeps its own **Audio** button; this switch only allows or forbids it. |
| **Tablet mic to Mac** | yes, live | The **RevDesk Mic** driver (installed once; macOS asks for an admin password) + microphone permission on the tablet |
| **Tablet camera to Mac** | yes, live | Camera permission on the tablet. Shown in the **Tablet Camera** window, and as the **RevDesk Camera** webcam: in every app if RevDesk is signed by a paid Apple Developer team, or through the DAL plug-in (one step in Recovery) only in apps that accept plug-ins, such as Zen and CapCut (not Discord desktop) |
| **Tablet clipboard to Mac** | yes, live (on by default) | No extra permission. Text copied on the tablet can be pasted on the Mac with ⌘V. Needs the new RevDesk app on both the tablet and the Mac |

**Tablet mic to Mac:**
- Turn on the **Tablet mic to Mac** switch. If the driver is not there yet, RevDesk installs it to `/Library/Audio/Plug-Ins/HAL/RevDeskMic.driver` and restarts Core Audio (the Mac's sound drops out for a moment).
- In Zoom, Meet, Discord, QuickTime, and other apps, choose the **RevDesk Mic** microphone. The driver also has a hidden device, "RevDesk Mic Feed", where RevDesk plays the tablet's sound. That device does not appear in the output list.
- When the tablet connects, the Mac asks for the tablet's mic. The first time, Android asks for microphone permission. Sound is sent as 16 kHz mono IMA-ADPCM (~70 kbps) over the control channel, so it works equally well over LAN, USB, VPN, and Cloudflare (WSS).
- The **Tablet mic active** chip means sound is coming in. **Allow microphone access on the tablet** means the permission was denied on the tablet: enable it in Settings → Apps → RevDesk → Permissions, then reconnect.
- The tablet uses the voice-call audio source (with an echo canceller if the device has one). If the Mac's sound is also played on the tablet's speaker, echo may still be heard; use earphones or turn off **Mac audio to tablet** during calls.
- CLI: `revdesk-host --mic` (the driver must already be installed). Removing the driver: `sudo rm -rf /Library/Audio/Plug-Ins/HAL/RevDeskMic.driver && sudo killall coreaudiod`.

**Tablet camera to Mac:**
- Turn on the **Tablet camera to Mac** switch. The first time, Android asks for camera permission. That switch is the only on/off control for the camera.
- The **Front camera · Switch** chip switches to the rear camera and back. The front camera is shown mirrored.
- The **Tablet Camera** window shows the live picture:
  - When RevDesk Camera can be used by other apps (the DAL plug-in is allowed or the Camera Extension is installed), the window is only a preview, as with a webcam. It does not appear by itself; open it with the **Tablet camera active · View** chip in the popover. Closing it does not turn the camera off.
  - Without RevDesk Camera, the window is the only place the camera is shown. It appears by itself when the camera is on, and closing it turns the switch off.
  - When the tablet disconnects, the window is hidden.
- The tablet sends H.264 1280×720 at up to 30 fps (~2.5 Mbps) over the control channel, so it works over LAN, USB, VPN, and Cloudflare (WSS). If the network stutters, the tablet drops frames and starts again from a keyframe.
- **RevDesk Camera** is RevDesk's own system camera (a Camera Extension in `mac-host/CameraExtension/`). It appears in Discord, Zoom, Meet, FaceTime, and every other Mac app. While the tablet is not sending a picture yet, it shows an instructions screen.
- Installing RevDesk Camera:
  1. The Apple ID in Xcode must be a member of the paid **Apple Developer Program**. Sign in at Xcode → Settings → Accounts.
  2. Run `mac-host/build-app.sh`. The script uses the first paid team Xcode knows (or `REVDESK_TEAM=<team id>`), and Xcode creates its signing profile. Step `[3c/4]` must print `disertakan` (included).
  3. Copy `mac-host/build/RevDesk.app` to `/Applications` and open it from there. macOS only installs extensions from that folder.
  4. Turn on **Tablet camera to Mac**. When the chip says **Allow RevDesk Camera in System Settings**, click the chip, then enable RevDesk Camera in General → Login Items & Extensions → Camera Extensions.
  5. In Discord (Settings → Voice & Video → Camera) or another app, choose **RevDesk Camera**.
- Only RevDesk (signing ID `com.revdesk.host`) may send pictures to RevDesk Camera; other apps are refused.
- **Without a paid account: the DAL plug-in.** `build-app.sh` also builds `RevDeskCamera.plugin` (`mac-host/Drivers/RevDeskCamera/`), an old-style camera plug-in that does not need to be signed by a paid team. When the camera switch is turned on, RevDesk installs it to `/Library/CoreMediaIO/Plug-Ins/DAL` through an admin prompt.
  - macOS only loads third-party plug-ins after one override is changed from Recovery (only once; SIP stays on). The **RevDesk Camera: allow once in Recovery (click)** chip in the popover shows these steps and can copy the commands:
    1. Shut down the Mac. Hold the power button until "Loading startup options" appears, then choose Options → Continue.
    2. If asked, choose an admin account and enter its password.
    3. Open Utilities → Terminal, run `system-override legacy-camera-plugins-without-sw-camera-indication=on`, then `reboot`.
    4. Check from macOS: `system-override legacy-camera-plugins-without-sw-camera-indication` must print `= on`.
  - After that, reopen the app, then choose **RevDesk Camera**.
  - The plug-in is only loaded by apps that accept code from other teams (`disable-library-validation`). Checked on this Mac on 2026-12-28 (from the apps' code signatures, and with a test process signed by another team, which did not see RevDesk Camera):
    - Works: Firefox-based browsers (Zen), CapCut, Microsoft Outlook and PowerPoint (sandboxed without library validation; a similar test process saw RevDesk Camera).
      - Zen: the plug-in loads in its main process, where Firefox reads the camera. The content processes (`plugin-container`) do not touch the camera. Checked with a copy of Zen run without a window (`--headless`) and a page that calls `enumerateDevices()`.
      - The web version of Discord (discord.com/app) in Zen has not been tested yet, because it needs a Discord account.
    - **Discord desktop does not work.** Its call camera list is built in the renderer process (which loads `discord_voice.node`), and that process uses library validation. The plug-in does load in Discord's VideoCaptureService process, but the call camera menu does not use that process.
    - Does not work: Chrome (all its helpers use library validation), Safari, the Zoom app, Microsoft Teams, WhatsApp, Telegram, FaceTime, Photo Booth, QuickTime.
    - For those apps, share the **Tablet Camera** window as a screen share, or use the Camera Extension above (the only way that covers every app).
  - Consequence of the override: the camera indicator in the menu bar does not light up while RevDesk Camera is in use.
  - RevDesk writes 1280×720 BGRA frames to `/tmp/com.revdesk.camera.<uid>` (mode 0600), and the plug-in inside the app using it reads them at 30 fps. Without new frames, the camera shows a dark screen.
  - Checking that the plug-in loaded: `log show --last 10m --predicate 'subsystem == "com.revdesk.camera.dal"'` prints `RevDesk Camera loaded in …`, then `started in …` when an app turns the camera on.
  - Removing it: `sudo rm -rf /Library/CoreMediaIO/Plug-Ins/DAL/RevDeskCamera.plugin`.
- **Allow camera access on the tablet** means the permission was denied: enable it in Settings → Apps → RevDesk → Permissions, then reconnect. **Could not open tablet camera** usually means another app on the tablet is using the camera.
- A tablet with an older RevDesk app does not announce a camera, so the Mac does not request it.

**Tablet clipboard to Mac:**
- Text copied on the tablet goes into the Mac's clipboard; paste it on the Mac with ⌘V (from the Mac's keyboard, the Mac key row on the tablet, or a Bluetooth keyboard). Only tablet → Mac, and only text (not images or files), up to 64 KB.
- The **Tablet clipboard to Mac** switch in the RevDesk menu is on by default. Turning it off stops sends from the tablet immediately. CLI: `revdesk-host --no-clipboard`.
- When text is sent:
  - **Automatically.** On Android 10 and later, an app may only read the clipboard while it is in the foreground. So text copied in another app (for example Chrome on the tablet) is sent as soon as RevDesk is opened again. Copies made inside RevDesk itself, for example **Copy Screen** in the terminal, are sent immediately. On Android 7–9, every copy is sent immediately, also while RevDesk is in the background.
  - **Copy to Mac**. Select text in an app (Chrome and most other apps), then choose **Copy to Mac** in the text menu (if it is not visible, it is under ⋮), or share the text through **Share → Copy to Mac**. This does not open RevDesk and always sends, even text identical to the previous one. If it is not sent, a toast explains why (not connected, the switch on the Mac is off, an older RevDesk on the Mac, or the text is too long).
- The **Copied to Mac** toast appears on the tablet every time text reaches the Mac's clipboard. Android 12 and later may also show a short system notice that RevDesk read the clipboard, each time RevDesk picks up newly copied text. That is normal.
- On connecting, whatever is already in the tablet's clipboard is not sent, so the Mac's clipboard is not overwritten with an old copy. The same text is not sent twice automatically either.
- The chip in the RevDesk menu says **Last at HH:mm · N characters** after text arrives. **Update RevDesk on the tablet** means the app on the tablet does not support the clipboard yet. The host log only records the number of characters, never the content.

## Touch control

| Gesture on the tablet | Trackpad mode (default) | Touch mode (*Touch*) |
|---|---|---|
| 1-finger slide | Moves the cursor **relatively**, from anywhere (the cursor does not jump to the touch point; it can also cross over to the MacBook screen) | Left-button drag right at the touch point |
| 1-finger tap | Left click at the current cursor position | Left click at the touch point |
| Double tap | Double click at the current cursor position | Double click at the touch point |
| Tap then slide right away (tap-drag) | Left-button drag from the current cursor position | — (slide 1 finger directly instead) |
| Hold still (~0.5 s) / 2-finger tap | Right click at the current cursor position | Right click at the touch point / between the fingers |
| 2-finger slide | Scroll at the current cursor position (without moving the cursor) | Scroll under the two fingers |
| 2-finger pinch | **Local zoom** of the tablet screen (`1.0×–4.0×`) & moving around the zoomed area (*pan*) without disturbing the Mac; can be turned off in the connect panel / HUD | Same |
| 3-finger swipe up / down | **Mission Control** / **App Exposé**, opening along with the fingers | Same |
| 3-finger swipe left / right | Move to the Space on the right / left; the Space slides along with the fingers | Same |
| 3-finger tap | Show/hide the HUD & the **Mode: Trackpad / Touch** toggle button | Same |

- The Mac's cursor jumps to the touched point. A click is only sent when the finger lifts, and a drag only starts once the finger has moved a few pixels. That way, a second finger arriving a moment later never leaves a stray click.
- Touch positions are mapped to the "RevDesk SM-T285" display.
  - In mirror mode (Share entire screen), the whole tablet stands for the whole Mac screen, so touches land on the point you see.
- Touch samples are sent as soon as they come from the touch panel, without waiting for the next screen frame.
- **3-finger swipes follow the fingers (macOS 27):** as on a Mac trackpad, Spaces and Mission Control move along with the fingers instead of jumping once. The direction is locked at the start (horizontal or vertical). When the fingers lift, the swipe **completes** if it has moved ≥ 30% of the screen width/height or was *flicked* in that direction, and **springs back** if it is released halfway or pulled back. Swipes apply to the RevDesk screen, because the cursor is moved there at the start of the swipe. A host on an older macOS, or an older host version, keeps the previous behaviour: `Ctrl+↑/↓/←/→` once per swipe. The *dock swipe* events used are not documented by Apple, so they may change in a later macOS version.
- Not supported yet: middle click.
- **Local zoom (`1.0×–4.0×`):** turn it on/off with the **Enable pinch to zoom on the tablet** checkbox in the connect panel, or on the 2nd row of the 3-finger HUD (**`Zoom: On / Off`**, **`−`**, **`1.0×`** to reset, **`+`**). Turning zoom off returns the screen to `1.0×` automatically. (Note: the pinch gesture works while touch control is on; the `−` / `1.0×` / `+` buttons in the HUD can still be used.)
- **Virtual keyboard (on the tablet screen):** turn it on/off with the **Keyboard: On / Off** button in the HUD (3-finger tap) or the checkbox in the connect panel. While it is on, **clicking a text field on the Mac** (detected through *Accessibility* without reading the text) **automatically brings up** the *compose bar* + keyboard on the tablet — there is also a **`⌨`** button in the bottom-right corner to open it by hand. Type in the preview box above the keyboard → tap **Send** to type the text into the active field on the Mac (there are also `⌫` and `↵` buttons). The text is cleared right after it is sent or when the bar is closed.
- **Mac keys above the virtual keyboard:** the row `⌃ ⌥ ⇧ ⌘ · esc tab · ← ↑ ↓ → · ⌘C ⌘V ⌘Z ⌘A · Type directly` appears above the typing box (it needs a host that accepts physical keyboard keys; on older hosts the row is hidden).
  - **Sticky ⌃ ⌥ ⇧ ⌘:** tap once (blue) for the next key only, tap again (dark blue, underlined) to lock, and tap a third time to release. Examples: ⌘ then the letter `c` on the tablet keyboard = ⌘C on the Mac, ⌘ ⇧ then `z` = ⌘⇧Z, ⌥ then ← = jump one word. Letters are sent as keys of the Mac's ABC (US) layout.
  - **esc, tab, the arrows,** and the **⌘C ⌘V ⌘Z ⌘A** shortcut keys are sent as real keys, so they combine with whatever modifiers are active (⇧ then → selects text). ⌫ and ↵ in the typing box do too.
  - **Type directly** (green when on, remembered): every letter goes straight to the Mac without **Send**, and ⌫ on the tablet keyboard deletes on the Mac. Good for Terminal, search fields, and apps without a text field. The tablet keyboard's suggestions and autocorrect are turned off in this mode.
- **Seeing the screen behind the keyboard:** while the keyboard is open, **slide two fingers** up to raise the Mac picture until the part covered by the keyboard is visible, and down to lower it again. Once the picture reaches its limit, the rest of the slide scrolls the Mac as usual. In Touch mode, the last tapped point (for example a text field at the bottom of the screen) is raised above the keyboard automatically when the keyboard appears. Taps still land exactly on the part of the picture you touch, and the picture goes back to its place when the keyboard closes.
- Turning touch control off: untick **Touch the screen to control the Mac** on the tablet, or run the host with `--no-input`.

### Mac lock (the Mac's keyboard and trackpad are locked, the tablet keeps control)

While the tablet controls the Mac, the Mac's keyboard, trackpad, mouse and media keys can be locked,
so that accidental touches on the MacBook do not get in the way.

- **Locking from the tablet:** 3-finger tap, then **Lock Mac** (lock Mac). An orange **🔒 Mac terkunci** (Mac locked) badge appears at the top right of the screen.
  Tap that badge (or **Unlock Mac** in the HUD) to unlock.
- **Unlocking from the Mac:** press **Ctrl+C** on the Mac's keyboard, or **click the trackpad 5 times quickly** (within 2 seconds).
  A Ctrl+C sent from the tablet stays an ordinary copy and does not unlock.
- **Unlocking from the menu bar:** the **Lock** row in the RevDesk popover has a **Open** button (it can be clicked from the tablet). The menu bar icon turns into an orange padlock while locked.
- The lock button only appears when the tablet's touches really control the Mac (Accessibility permission granted). Otherwise nothing could control the Mac while it is locked.

The lock opens by itself when:

| Event | When |
|---|---|
| The tablet disconnects (Wi-Fi off, tablet asleep, app closed) | Immediately, or ±4 seconds after the heartbeat stops (tested 2026-12-24) |
| Another tablet connects, the host is turned off, or touches no longer control the Mac | Immediately |
| RevDesk crashes, is quit, or the Mac restarts | Immediately. The lock state only exists in memory and is never saved |
| macOS disables the event tap and it cannot be re-enabled, or the Accessibility permission is revoked | ≤ 1 second (watchdog) |

Limitations:

- **Secure Input** (password fields, *Secure Keyboard Entry* in Terminal): while it is active, the Mac's keyboard is **not** locked and Ctrl+C cannot be read. The trackpad stays locked. The tablet and the menu bar show a warning; unlock with 5 quick clicks or from the tablet.
- The power/Touch ID button, closing the lid, and the macOS login screen cannot be blocked. This feature prevents accidental touches; it does not replace the lock screen.
- Try it on your Mac first, without the tablet: `swift run -c release revdesk-host --lock-test` (from a Terminal that already has the Accessibility permission). The Mac is locked for at most 30 seconds, the cursor moves by itself every second in place of the tablet, and Ctrl+C or 5 clicks unlock it. At the end, a summary of the number of blocked events is printed (what was typed is never read).

### Bluetooth mouse & keyboard (paired to the tablet)

A Bluetooth mouse and keyboard can be paired directly to the tablet. While streaming, they
control the Mac on the RevDesk screen, just like touch.

- **Pairing:** in the connect panel, tap **Bluetooth mouse & keyboard…**. This screen lists the devices that are already paired, with their status (**Connected / Disconnected**) and **Connect**, **Disconnect** and **Forget** buttons. For a new device: put the mouse/keyboard in pairing mode, tap **Search for devices**, then **Pair**. If the keyboard asks for a code, type the code shown and press Enter. Once paired, RevDesk connects its HID profile right away.
- Android 7 only gives Bluetooth scan results to apps that have the **Location** permission. RevDesk asks for it the first time it scans, but does not read the location. Android 12+ asks for the **Nearby devices** permission.
- By default the list only shows keyboards, mice, and devices without a type that have a name (most Bluetooth LE mice). Tick **Show all types of Bluetooth devices** to see everything.
- Pairing only works from the connect panel, not while streaming: Android's pairing dialog pauses the app, and a paused app stops the stream.

| Device | What happens on the Mac |
|---|---|
| Moving the mouse | The Mac's cursor follows the mouse position on the picture (absolute, limited to the RevDesk screen). The Android pointer is hidden because the Mac's cursor is already visible in the picture |
| Left / right click, hold and drag | Left / right click, drag |
| Mouse wheel | Scrolls ±40 pt per notch, at the cursor position. Wheel away from you = the content moves down, like a mouse with *natural scrolling* off |
| Keyboard keys | Forwarded one by one as Mac keys: letters, digits, punctuation, Return, Tab, Esc, Delete, arrows, Home/End/PgUp/PgDn, F1–F12, keypad, and modifiers (⇧ ⌃ ⌥ ⌘) including their combinations. The characters produced follow the keyboard layout on the Mac |

- **Ctrl ↔ ⌘ swapped (on by default):** Android 7 grabs **⌘/Windows + letter** for its own app shortcuts before any app receives it (tested 2026-12-25: Meta+C opened Contacts). That is why RevDesk swaps the two: **Ctrl+C on the keyboard = ⌘C on the Mac**, Ctrl+Shift+← = ⌘⇧←, and the ⌘/Windows key becomes Control. Untick **Tukar Ctrl ↔ ⌘** (swap Ctrl ↔ ⌘) on the Bluetooth screen to send the keys as they are.
- The keyboard's volume and media keys stay with the tablet. While the virtual keyboard's *compose bar* is open, typing on the physical keyboard goes into that box, not straight to the Mac.
- Clicks on the HUD, the `⌨` button, or the lock badge still work on the tablet. A right mouse click is never treated as the Back button, so it does not end the stream.
- The keyboard needs a new host (the `INPUT_HARDWARE_KEY` message). Older hosts do not advertise this feature, so the tablet does not send them keys and does not break the connection. The mouse still works on older hosts because it uses the existing pointer and scroll messages.
- **SM-T285 ROM bug (unofficial LineageOS 14.1 `gtexslte`, build 2021-06-11):** `/dev/uhid` is owned by the `net_bt_stack` group, but the Bluetooth service is not in that group. As a result *every* Bluetooth mouse/keyboard is disconnected immediately (`bta_hh_co_open: failed to open uhid, err:Permission denied` in logcat), also from Android's Settings. After several failed attempts, Android also runs out of HID slots (`exceeded the maximum supported HID device number 8`) until Bluetooth is turned off and on again. RevDesk now recognises this instant rejection and explains it. The fix on the tablet (once, needs **Developer options → Root access → ADB only**): `adb root`, then `chown system:bluetooth /dev/uhid`, plus a `/system/etc/init/revdesk-uhid.rc` script that repeats it on every boot (installed 2026-12-25).
- If **Connect** is not available on a particular Android version (the hidden API changed), RevDesk offers to open Android's Bluetooth settings (**Android Bluetooth settings**).

### Full Mac control (the Bluetooth mouse & keyboard control the whole Mac)

With the small `revdesk-inputd` daemon on the tablet, a Bluetooth mouse and keyboard paired to the tablet
control **the whole Mac** while streaming, not just the RevDesk screen. There is only one cursor, the macOS
cursor: the Bluetooth mouse and the MacBook trackpad move the same cursor, and the cursor moves freely between
the tablet screen and the MacBook screen.

- **Install once** (needs **Developer options → Root access → ADB only** while installing; afterwards root may be turned off again, as init starts the daemon on every boot):
  ```bash
  bash android-app/tools/install-inputd.sh             # build (NDK), install, start
  bash android-app/tools/install-inputd.sh --uninstall # stop and remove
  ```
  The script also reinstalls the `/dev/uhid` fix above.
- **How it works:** the daemon reads Bluetooth and USB mice/keyboards from `/dev/input`. Only while RevDesk is streaming and in the foreground does the daemon *take over* those devices (`EVIOCGRAB`): the Android pointer disappears and Android does not receive their keys. Relative motion is sent to the host (`INPUT_MOUSE_REL`), and the host moves the macOS cursor from its current position with macOS-style acceleration, kept within all the displays. As soon as streaming stops, the app goes to the background, or Full control is turned off, the devices go straight back to being the tablet's mouse/keyboard and any keys still held down are released.
- The daemon runs as `system:input`, not root, and only accepts connections from the RevDesk app's uid (abstract socket `@revdesk-input`).
- **Settings** on the **Bluetooth mouse & keyboard…** screen → the **Full Mac control** section: the daemon status and the detected devices, the **Bluetooth mouse & keyboard control the entire Mac** (on by default) checkbox, and **Swap Ctrl ↔ ⌘ in this mode** (off by default). Android no longer sees the keys, so ⌘C and the like reach the Mac directly without swapping; turn the swap on only for a PC keyboard whose Ctrl key you want to use as ⌘. The HUD shows `BT: Full Mac control (n)` while it is active.
- Left/right/middle click, the mouse's Back/Forward buttons, vertical and horizontal wheels (following the Mac's *natural scrolling* setting), and all keyboard keys including modifier combinations are forwarded. Caps Lock becomes a modifier state.
- Needs a new host (the `mouseRelative` feature). On an older host or without the daemon, RevDesk falls back to the mode above automatically (the mouse is limited to the RevDesk screen).
- **Limitations:** while the devices are taken over, the Bluetooth keyboard's volume and media keys do not reach the tablet, and the physical keyboard cannot type into the virtual keyboard's *compose bar*. The volume buttons on the tablet itself still work. Over Wi-Fi, cursor motion follows the network latency (usually a few ms on a LAN).

### File & Terminal (the Mac's Home files and a Mac terminal from the tablet)

While streaming, **tap with three fingers** to open the menu, then choose **File & Terminal**. The Mac screen is replaced by
a page with a file manager for the Mac's Home folder and a terminal connected to a Mac shell. While this page
is open, video is paused to save battery and bandwidth, but the connection stays alive. **← Mac Screen**
or the Back button brings the Mac screen back.

- **Permission on the Mac:** this feature is **off by default**. Turn on **Allow tablet files & terminal** in the RevDesk menu (CLI: `revdesk-host --remote-access`). Only tablets **saved on the Mac** (already paired) are served,
  over every path (LAN, Remote, WSS). Turning the switch off closes running transfers and shells immediately.
- **Files:** browse Home (folders first, then by name; tick **Hidden** (hidden) for dotfiles), download to the tablet
  (**Download to Tablet**, then choose where to save), upload one or more files from the tablet (**Upload**; existing names are not
  overwritten, so you get `name 2.ext`), new folder (**New Folder**), rename (**Rename**), delete (**Move to Trash**:
  it goes to the Mac's Trash and can be restored), and open on the Mac (**Open on Mac**, which opens the file with the Mac's default app).
  Hold an item for its full menu.
  - Everything is confined to the Home folder. `..` paths, absolute paths, and symlinks pointing outside Home are refused,
    and such symlinks are not shown.
  - Transfers run in 48 KiB chunks with a window of 8 chunks and can be cancelled. Uploads are written to a temporary file
    and moved into place when finished, so an interrupted upload never leaves a half-written file.
- **Terminal:** a full `zsh` login shell in a *pty* (Termux emulator), so `vim`, `htop`, `less`, `ssh`, and colours
  work. There is a key row with ESC, TAB, CTRL, ALT, arrows, HOME/END, PGUP/PGDN, ^C, symbols, **Paste**, **Copy Screen**
 , font size A−/A+, ⌨ (keyboard), and **New Shell**. A Bluetooth keyboard types straight into the terminal.
  - **Windows and splits** as in iTerm2. The tabs above the terminal are windows: **+** opens a new window, tap a tab
    to switch, hold a tab to close the window and its shells. **Split Right** (split right) and **Split Down** (split down)
    divide the active pane, and the divider can be dragged. **Close Pane** closes the active pane and its shell;
    `exit` also closes its pane. The active pane has a green outline, and tapping another pane moves the keyboard there. Tab
    titles follow the shell's working folder, and `·2` means that window holds 2 panes.
  - Each pane is its own shell on the Mac, at most **16** per tablet. A Mac still running an older RevDesk only
    serves one pane: the other panes are closed on connecting, and the split buttons ask for RevDesk on the Mac to be updated.
  - Bluetooth keyboard shortcuts: **⌘** or **Ctrl+Alt** plus D (split right), ⇧D (split down), T (new window),
    W, `[` `]` (previous/next pane), ⇧`[` ⇧`]` (previous/next window), 1–9
    (the n-th window). Newer Android versions keep ⌘+letter for themselves, so use Ctrl+Alt there.
  - On Android 11 and later, the page stops above the on-screen keyboard, so all panes and the key row stay visible.
    On older Android versions, the on-screen keyboard still covers the bottom of the terminal.
  - **iTerm2 colours:** the background, text, cursor, and 16 ANSI colours are taken from the default iTerm2 profile on the Mac. If
    that profile uses separate colours for light and dark mode, the colours for the macOS mode at the moment the
    tablet connects are used. The colours are read again every time the tablet connects. Without iTerm2, the terminal uses its built-in colours.
  - Shells **stay alive for 10 minutes** when the connection drops. As soon as the tablet reconnects, each pane goes back to its shell and
    its screen is replayed. Shells the tablet no longer holds (for example after RevDesk was closed from Recents)
    are ended when the tablet reconnects. Shells are closed when the switch is turned off, another tablet connects, or the host
    stops.
  - Shells run as the Mac user with a clean environment (`HOME`, `USER`, `PATH`, `TERM=xterm-256color`, …).
    No other variables from the host, tokens included, are carried over.

## Diagnostics

- **`revdesk-host --test-pattern`**: sends a synthetic moving pattern.
  - No virtual display, no screen recording, and no Extend question from macOS.
  - Good for testing the Wi-Fi, the decoder, and the tablet's latency without the Screen Recording permission.
  - The Local Network permission is still needed for UDP.
- **`bash android-app/smoke.sh <mac-ip> [port] [pin] [seconds] [udp|tcp] [out.h264]`**: a test client, run from a computer, that uses the app's networking code.
  - Reports the authentication time, fps, bitrate, first frame, UDP gaps, and RTT.
  - While a tablet is connected and has been active within the last 4 seconds, a second client is refused with BUSY.
- **`adb logcat -s RevDesk`**: a HUD line every 5 seconds, good for long tests.
- **`bash android-app/tools/decoder-probe.sh`**: measures how many frames the tablet's decoder holds back.
  - Uses a synthetic stream from `revdesk-host --selftest-encode`.
  - Result on the SM-T285: frame N only comes out after frame N+1 goes in, whatever the SPS contains (level, `max_dec_frame_buffering`, and POC type 2 were tried).
- **Touch testing without touching macOS:** run `revdesk-host --test-pattern`, then connect the tablet.
  - In this mode touches are only written to the host log (`Touch (test, not sent to macOS): …`), so the Accessibility permission is not needed.
  - `bash android-app/tools/touch-probe.sh [dtap|tap2|tap3|scroll|flick|pinch|swipe3u|swipe3d|swipe3l|swipe3r|swipe3|all|tap:X,Y|scroll:Y,DY|swipe3:DX,DY,MS,HOLD|wheel:X,Y,N|rclick:X,Y|combo]` plays one- to three-finger gestures as real touchscreen events. `adb shell input` only has one finger. `wheel`, `rclick` and `combo` imitate a Bluetooth mouse and keyboard (mouse wheel, right click, Ctrl+C and Ctrl+Shift+← with the modifiers held); with a `--test-pattern` host the result shows up as `keyboard fisik …` (physical keyboard) lines in the host log, without what was typed.
  - `bash android-app/tools/fake-bt-input.sh` (needs adb root) creates a fake Bluetooth mouse + keyboard through `uinput` and plays a fixed script: movement, left/right/middle click, Back, wheel, Meta+C, Ctrl+Shift+←. With a `--test-pattern` host and Full control on, the host log shows `mouse fisik …`, `roda mouse fisik …` and `keyboard fisik …` lines, without moving the Mac.
- **USB cable (no Wi-Fi / the most stable latency):**
  1. Turn on **USB debugging** on the SM-T285 and plug the USB cable into the Mac (make sure `adb` is installed, from the Android SDK / Homebrew).
  2. In `RevDesk.app`, turn on the **USB cable (adb reverse)** (USB cable) switch (before pressing the main switch) — or via the CLI: `revdesk-host --usb` (add `--usb-serial <serial>` if more than 1 adb device is connected).
  3. The **USB** status changes to `Ready · SM-T285 (127.0.0.1:47910)` (ready) and the **`USB`** QR segment becomes available automatically.
  4. On the tablet, tap the **USB cable** button and enter the PIN (or tap **Scan QR** and point it at the `USB` tab). The transport is locked to **TCP** automatically, directly over `adb reverse` (`~1 ms`), while the `LAN`, `VPN`, and `WSS` modes keep working as usual.
- **Unit tests:**
  - `cd mac-host && swift test` (142 tests, including 4 camera protocol tests, 4 USB cable mode tests, 13 Mac lock filter tests, 3 finger-following swipe tests, and 4 sliding-Space detector tests);
  - `bash android-app/test.sh` (117 tests): 29 protocol/reassembler tests, 1 camera protocol test, 9 client loopback tests (including the WebSocket session), 52 touch gesture recogniser tests (including 10 pinch zoom & scroll anti-conflict tests and 5 finger-following swipe tests), 3 IMA-ADPCM decoder tests, 5 saved host tests, 7 RFC 6455 WebSocket tests, 2 QR payload tests (`lan`, `remote`, `wss`, `usb`), 6 device pairing tests, and 3 tests for sliding the screen behind the keyboard.

## Wi-Fi tuning

The SM-T285 only supports **2.4 GHz** Wi-Fi (802.11 b/g/n). After the decoder, the Wi-Fi contributes the most jitter.

1. **Turn off AWDL on the Mac while using RevDesk:** `sudo ifconfig awdl0 down`.
   - AWDL serves AirDrop, Handoff, Universal Control and Sidecar. While it is active, it hops channels periodically and causes Wi-Fi stalls of tens to hundreds of milliseconds.
   - The host shows this tip when AWDL is active.
   - AWDL turns back on by itself when those features are used or after a restart; to turn it on by hand: `sudo ifconfig awdl0 up`.
2. If the router is dual-band, connect the **Mac to 5 GHz** and the tablet to 2.4 GHz on the same router, so that the Mac does not use 2.4 GHz airtime too.
3. On the router:
   - choose a quiet 2.4 GHz channel (1, 6, or 11) with a 20 MHz width;
   - enable **WMM**, because the host marks video with DSCP EF;
   - turn off *AP isolation*.
4. Keep the tablet close to the router, and turn off the tablet's Bluetooth when it is not in use (it shares the 2.4 GHz radio).
5. **Stay at 60 fps.** The decoder holds one frame, so at 60 fps that hold is 16.7 ms, while at 30 fps it is 33 ms. Lower the bitrate if `lost` keeps rising.
6. If the decoder is overwhelmed (`input full` rises, `display` < 60), try a smaller resolution, for example `--width 1024 --height 640`. The picture is scaled up to the tablet screen and looks slightly softer. This option has not been tested on a device yet.

## Using it from a different network (remote / across countries)

RevDesk itself sends video, audio, touches, and keystrokes **without encryption**, to stay light on the SM-T285. Therefore:
- **Across subnets / local VLANs:** no VPN needed. Enter the Mac's IP by hand (or pick it from **Saved hosts**). If the router blocks UDP between subnets, the tablet switches to TCP by itself.
- **Over the internet / across countries (no VPS):** use **ZeroTier Personal** (free for up to 10 personal devices, 1 network, automatic *NAT traversal* + built-in E2EE):
  1. Create a free account at `my.zerotier.com` and create 1 network (note the 16-digit **Network ID**).
  2. On the Mac: install ZeroTier, join the Network ID, then approve it (*Authorize*) in the dashboard. The ZeroTier IP address appears automatically on the **VPN** row in `RevDesk.app` and in the `revdesk-host` CLI banner.
  3. On the **SM-T285 (Android 7.1.2 / API 25):** install **ZeroTier One v1.12.x** (the latest releases, v1.14+/v1.16+, require Android 8.0 / API 26+). Join the same Network ID, then *Authorize* it in the dashboard.
     - *Security note:* `v1.12.x` is an old release that no longer gets the latest security updates.
  4. Run the host with `--remote` (and optionally `REVDESK_SECRET="long-passphrase-12+-characters"` or the **PIN / Key…** (PIN / key) button in `RevDesk.app`).
  5. On the tablet, tick **Remote mode (VPN / across networks)**, enter the Mac's ZeroTier IP, save it to **Saved hosts**, enter the secret, then connect.
- **A newer alternative (if you have a public IP/IPv6 at home or a small VPS):** use the **official WireGuard** app, because it still fully supports **Android 7.0 (API 24+)** and keeps getting security updates. *(The official Tailscale & NetBird apps currently require Android 8.0 / API 26+.)*
- **Cloudflare Tunnel (`WSS :443`, for strict public Wi-Fi that blocks VPN/UDP, such as `STARBUCKS WIFI`):**
  1. Install `cloudflared` on the Mac: `brew install cloudflared`. *(The SM-T285 tablet does not need any VPN app.)*
  2. **Quick Tunnel** (no Cloudflare account/domain; the URL changes on every start):
     - In `RevDesk.app`: turn off the main switch → turn on **Cloudflare Tunnel (WSS :443)** → turn the main switch on again. Copy the **`wss://…trycloudflare.com` URL** and the 16-character passphrase shown in the popover.
     - Or via the CLI: `.build/release/revdesk-host --tunnel` (add `REVDESK_SECRET="passphrase-12+-characters"` if you want a fixed passphrase).
  2b. **A fixed address without a domain (workers.dev relay, recommended for Quick Tunnel):** the Quick Tunnel URL changes every time RevDesk on the Mac restarts. This relay gives the tablet one address that does not change.
     - Once, on a free Cloudflare account: `npm i -g wrangler && wrangler login`, then `bash cloudflare-relay/deploy.sh`. The script deploys a small Worker `revdesk-relay-<random>` and writes `~/Library/Application Support/RevDesk/tunnel-relay.json` (mode 0600, holding the relay address and a registration token that is never printed).
     - Every time the Quick Tunnel is ready, `RevDesk.app` / `revdesk-host --tunnel` registers the new trycloudflare.com hostname with the relay. The popover, QR, and log then show **`wss://revdesk-relay-….workers.dev`** instead of the trycloudflare URL.
     - On the tablet, scan the **WSS** QR (or enter the relay address) **once**. After that the Mac may quit, restart, or change networks: the saved tablet reconnects through the same address, without scanning again. The passphrase does not need to be entered again either, because the tablet is already saved as a device.
     - The relay only forwards WebSocket. RevDesk's pairing (a passphrase of ≥ 12 characters or the device key) still protects the session. One relay serves one Mac. If the relay cannot be reached, the host tries 4 times and then shows the plain trycloudflare URL as a fallback.
     - Check: `curl https://<relay-address>/_revdesk/health`. Change the token: `deploy.sh --new-token`. Remove: `deploy.sh --remove`.
  3. **Named Tunnel** (your own domain on Cloudflare; a fixed URL for *Saved hosts*):
     - Via a token: `export CLOUDFLARED_TUNNEL_TOKEN="..."` then run `revdesk-host --tunnel-token-env` (or open `RevDesk.app` with that env). The token is passed to the child process through the `TUNNEL_TOKEN` env, never through CLI arguments or `UserDefaults`.
     - Via a local config (`~/.cloudflared/config.yml`): `revdesk-host --tunnel-name <tunnel-name>`.
     - Via a separate `cloudflared` you run yourself: `revdesk-host --tunnel-url wss://revdesk.yourdomain.com`.
  4. On the **SM-T285**, enter the `wss://...` URL directly in the address field (the app automatically locks the transport to **TCP + TLS**, `Mode Remote`, defaults to `30 fps / 1 Mbps` with audio off, and asks for a **Passphrase Tunnel** (tunnel passphrase) of ≥ 12 characters).
  5. **Security & *fair use* notes:** the WebSocket listener only binds `127.0.0.1:47911` (no Bonjour), 6-digit PINs are refused, non-loopback `ws://` is refused, and a `PING` *keepalive* is sent every 2 seconds (safely under Cloudflare's 100-second timeout). Keep the bitrate light (`0.5–1 Mbps`) in line with Cloudflare's *fair use* policy, and follow the policy of the Wi-Fi you are using.
- **Latency to expect across countries:** usually **120–300 ms** (internet RTT + ~45 ms of SM-T285 decoding); suitable for terminals, documents, dashboards, and light control at **15–30 fps / 0.5–1 Mbps**.

## Verification checklist on the SM-T285

- [ ] **Glass-to-glass:**
  - For the measurement, temporarily choose **Share entire screen** (mirror) for the RevDesk display, so that a millisecond stopwatch (for example in a browser) shows on the MacBook and the tablet at once.
  - Photograph both at the same time with a phone camera, ≥10 times. The difference between the numbers is the latency; take the median.
  - When done, switch back to Extend.
- [ ] **Typing on a still screen** (for example in TextEdit on the tablet screen): every letter appears right away, without waiting for the next movement.
- [ ] **Swiping on the laptop:** switch Spaces on the MacBook screen, including to a Space that has not been opened for a while. The tablet screen stays still and no black blocks appear, either while sliding or afterwards.
- [ ] **30-minute test:** drag windows and scroll text. Watch `adb logcat -s RevDesk` (`display`, `lost`, `input full`) and the tablet's temperature.
- [ ] **Fallback:**
  - choose TCP in the app, the picture keeps running;
  - without the Local Network permission, the tablet switches to TCP within ~3 seconds;
  - choose 30 fps, the HUD shows 30.
- [ ] **Reconnect:**
  - turn the tablet's Wi-Fi off and on, the connection recovers by itself (backoff 1/2/4 seconds);
  - restart `revdesk-host` with the same `--pin`, the tablet connects again.
- [ ] **Background:**
  - Home or switch apps, then open RevDesk again → the Mac screen shows right away, without "memverifikasi PIN" (verifying PIN) and without reconnecting (the session port on the Mac stays the same);
  - turn the tablet screen off briefly, then on → same;
  - close RevDesk from Recents → the session ends within ~1 second and the notification disappears;
  - **Disconnect** in the notification → the session ends and the notification disappears; opening RevDesk shows the connect screen.
- [ ] **Bluetooth mouse & keyboard:** pair through **Bluetooth mouse & keyboard…**, the status becomes **Connected**. While streaming: the mouse moves the Mac's cursor, left/right click and the wheel work; in TextEdit, typing appears, Ctrl+C / Ctrl+V copy and paste, Shift+arrow selects text, Esc closes dialogs.
- [ ] **Full Mac control** (after `install-inputd.sh`, with a new `RevDesk.app`): the Bluetooth screen shows the daemon running and the mouse/keyboard detected; while streaming the HUD shows `BT: Full Mac control`, the Android pointer disappears, the Mac's cursor can move to the MacBook screen, the Mac's trackpad moves the same cursor (still one cursor), the wheel direction matches the trackpad, ⌘C from the keyboard copies on the Mac without opening Contacts; press Home → the mouse goes back to being the tablet's mouse.
- [ ] **Audio** (new host):
  - off by default at first; tick **Play Mac audio on the tablet** then play a video/music on the Mac → the sound is heard on the tablet without disturbing the video;
  - 3-finger tap → the **Audio: On / Off** button turns audio off and on live without reconnecting;
  - the Mac's speakers may still play (turn them down/mute them on the Mac by hand if you don't want doubled sound);
  - test in the TCP fallback mode and in UDP mode (`RevDesk.app`);
  - press Home then open RevDesk again → audio stops while paused and plays again when reopened.
- [ ] **Across networks / Remote (ZeroTier or a phone hotspot):**
  - take the SM-T285 off the home Wi-Fi and connect it to a phone's 4G/5G hotspot (both joined to the same ZeroTier network);
  - `RevDesk.app` / the CLI with `--remote` shows the VPN address separately from the LAN one;
  - the tablet connects through **Saved hosts** with a passphrase of ≥ 12 characters at `15/30 fps` & `0.5–1 Mbps`, and reconnecting recovers when the tablet's network is turned off and on;
  - entering a bare public IP (e.g. `1.1.1.1`) brings up a yellow warning banner on the tablet;
  - the old LAN mode (mDNS + 6-digit PIN) still works normally, with no regressions.
- [ ] **Cloudflare Tunnel (`WSS :443`):**
  - turn on Quick Tunnel on the Mac (hotspot), connect the SM-T285 on strict Wi-Fi (`STARBUCKS WIFI`, ZeroTier off) to `wss://*.trycloudflare.com` with a passphrase of ≥ 12 characters;
  - verify that the HUD shows `WSS`, video runs at `15/30 fps` & `0.5–1 Mbps`, touch works, optional audio works, and reconnecting recovers when the Wi-Fi is turned off and on;
  - verify that `ws://example.com` and a 6-digit PIN are refused when using the tunnel, and that LAN mode (`47910` + UDP) still works normally.
- [ ] **The tablet keyboard covers the screen:**
  - Touch mode: tap a text field at the bottom of the Mac screen, open the keyboard → the field rises above the keyboard and typing goes into it;
  - slide two fingers down/up above the keyboard → the picture moves down/up, and once it reaches its limit the Mac scrolls too;
  - tap something while the picture is raised → the click lands on the touched point; close the keyboard → the picture is full again.
- [ ] **Mac lock (Lock Mac):**
  - `revdesk-host --lock-test`: the Mac's keyboard, trackpad, clicks, scrolling and volume keys do nothing; the cursor still moves by itself; Ctrl+C unlocks;
  - repeat, and unlock with 5 quick clicks on the trackpad;
  - from the tablet: **Lock Mac** → the 🔒 badge appears, the tablet's touches still control the Mac, the Mac's trackpad does nothing;
  - Ctrl+C on the Mac → the toast "unlocked from the Mac (Ctrl+C)" on the tablet; Ctrl+C from the tablet's virtual keyboard does not unlock;
  - lock again then turn off the tablet's Wi-Fi → within ±5 seconds the Mac's trackpad works again;
  - click a password field on the Mac while locked → a Secure Input warning on the tablet and in the menu bar.
- [ ] **File & Terminal:**
  - switch off → the three-finger menu does not show **File & Terminal**; turn it on → the button appears;
  - open the page → the Mac video stops, the contents of Home show; **← Mac Screen** → the picture comes back;
  - new folder, rename, delete (check that the item is in the Mac's Trash), upload a photo from the tablet, download a file to the tablet, open a file on the Mac;
  - terminal: `ls`, `vim` (ESC/:wq from the key row), `htop`, rotate the tablet (the terminal size follows);
  - **Split Right**, **Split Down**, and **+** → each pane has its own shell (a different `tty`) and `tput cols`
    matches its width; drag the divider; `exit` in one pane → that pane disappears; hold a tab → the window closes;
  - on-screen keyboard open (Android 11+) → the bottom pane and the key row stay above the keyboard;
  - Bluetooth keyboard: Ctrl+Alt+D, Ctrl+Alt+T, Ctrl+Alt+W, Ctrl+Alt+] and Ctrl+Alt+1 work;
  - the terminal colours match iTerm2 on the Mac (background, text, prompt colours), also in new split panes and after `reset`;
  - turn off the tablet's Wi-Fi briefly → after reconnecting, all windows and panes come back with their screen contents.
- [ ] **Tablet clipboard to Mac:**
  - on connecting, the Mac's clipboard does not change;
  - copy text in the tablet's browser → the **Copied to Mac** toast appears right away on the SM-T285 (Android 7), or as soon as RevDesk is opened again on Android 10+; ⌘V in TextEdit on the Mac pastes that text, and the chip says **Last at HH:mm · N characters**;
  - select text → **Copy to Mac** in the text menu, and **Share → Copy to Mac** → both arrive without opening RevDesk;
  - text with emoji and non-Latin letters stays intact; text > 64 KB is refused with a toast;
  - turn off the switch on the Mac → **Copy to Mac** answers **Turn on “Tablet clipboard to Mac”…** and the Mac's clipboard does not change.
- [ ] **Ctrl+C on the host:** the virtual display disappears and windows go back to the MacBook.
- [ ] **Touch** (after the Accessibility permission):
  - tap icons/buttons; double-tap a file in Finder to open it;
  - drag a window by its title bar; select text by touching and dragging;
  - hold, and two-finger tap: the right-click menu appears;
  - two-finger scroll in Safari: the page moves in the direction of the fingers, and a quick swipe glides on;
  - three-finger swipe up/down/left/right: Mission Control, App Exposé, and moving to the Space on the right/left, all moving along with the fingers;
  - three-finger swipe halfway, then release without moving: the Space springs back; a short *flick*: the Space switches;
  - revoke the Accessibility permission: the HUD shows `waiting for permission`, and the screen keeps showing.

## Security

- The 6-digit PIN is random on every start. Pairing uses HMAC-SHA256 with a 32-byte nonce per connection, so the PIN is never sent over the network.
- PIN attempts are limited: 5 failures from one IP within 60 seconds block that IP for 30 seconds.
- Video datagrams are matched against a 64-bit `sessionId` and the tablet's IP. Other packets are dropped.
- **Video is not encrypted** (so that the tablet's CPU is not burdened). Use it only on private, trusted Wi-Fi.
- **Touch control means the tablet can click and scroll on the Mac**, like a mouse.
  - The host only accepts it after PIN authentication, only from a tablet that asked for it when connecting, and only if the terminal app has the Accessibility permission.
  - Touch commands are not encrypted either.
  - Someone who captures the handshake on the same Wi-Fi can guess the 6-digit PIN offline, then impersonate the tablet.
  - On shared or public Wi-Fi, run the host with `--no-input`, or don't use it at all.
- **The pairing QR contains the active PIN/passphrase** (`revdesk://connect?mode=<lan|remote|wss>&host=...&port=...&secret=...`). Don't share or screenshot that QR; the QR image is removed from memory automatically when the host stops. On Android, `ScanQrActivity` refuses 6-digit PINs for `wss` as well as non-loopback `ws://`, and never logs or stores the QR's contents, in logs or on disk.
- The Mac lock (**Lock Mac**) turns off the Mac's local input, but gives the tablet no new rights: an authenticated tablet can already control the Mac. Ctrl+C and 5 clicks on the Mac always unlock and cannot be disabled from the tablet, so the person at the Mac can always take over. The event tap sees local keystrokes while locked, but only matches Ctrl+C and only counts events; their content is never recorded.
- Only one tablet is active at a time. Other tablets are refused with BUSY while the active tablet has communicated within the last 4 seconds; a tablet with the same IP may take over right away.
- Logs contain neither the PIN nor screen contents. The app does not store the PIN.
- **File & Terminal gives the tablet full access to the Home folder and a shell as the Mac user.** That is why this feature is off by default, only for saved (paired) tablets, and can be turned off at any time from the RevDesk menu. File and terminal data go over the same control channel: encrypted over WSS, but **not encrypted over LAN/Remote**. Turn it on only on trusted networks.
- **Tablet clipboard to Mac** only writes to the Mac's clipboard; the tablet cannot read the Mac's clipboard. The text goes over the control channel: encrypted over WSS, but **not encrypted over LAN/Remote**. Turn its switch off when you copy passwords or secret data on the tablet while connected over an untrusted network.

## Known limitations

- **RevDesk Camera** needs a paid Apple Developer Program account. macOS 14 and later only accept virtual cameras in the form of a *Camera Extension* (System Extension), and Xcode refuses that capability for a *Personal Team* ("Personal development teams … do not support the System Extension capability"). With a Personal Team, `build-app.sh` skips that extension.
  - Its replacement, the DAL plug-in, needs one step in Recovery and only loads in apps that accept plug-ins, such as Zen and CapCut. Discord desktop, Chrome, Safari, Zoom, Teams, WhatsApp, Telegram, and FaceTime refuse it (see **Tablet camera to Mac**).
  - The MatePad (Android 12) has no USB webcam mode (UVC); its USB functions are only HiSuite, MTP, and mass storage.
- `CGVirtualDisplay` is a private macOS API and may change in a major macOS update. All of it is isolated in `VirtualDisplayManager.swift`, so it is easy to adapt without touching capture, the encoder, or networking.
- The Screen Recording, Local Network, and Accessibility permissions must be granted by a person, once.
- Without automatic mirroring, the Extend or Share entire screen choice must be made by a person every time the host starts, because macOS does not remember it for virtual displays.
- When Share entire screen is chosen, the Mac's screen drops to the tablet's size for about 2 seconds before the host reverses the mirror.
- The SM-T285's decoder adds ~45 ms during continuous motion at 60 fps. When you touch, the picture on the tablet lags that far behind your finger.
- Touch control does not support pinch-zoom and middle click yet. Without `revdesk-inputd`, the Bluetooth mouse does not forward middle click and the side buttons either, and its cursor is limited to the RevDesk screen (Android 7 has no *pointer capture* yet); with Full Mac control (**Full Mac control**) both are solved.
- The sliding-Space detector depends on how macOS 27 arranges desktop windows during the animation. If a later macOS version changes that, black blocks may appear again while a Space slides on the laptop. Frames are still sent as usual, so there is no risk of the tablet screen freezing.

## Releases and CI

- **CI** (`.github/workflows/ci.yml`) runs on every push to `main` and every pull request:
  `swift test` + `RevDesk.app` + DMG installer on macOS, JVM tests + APK + `revdesk-inputd` on Linux. The build outputs can be
  downloaded from the run page for 7 days.
- **Windows CI** (`.github/workflows/windows-host.yml`) runs on Windows host changes and builds/tests the Inno Setup installer and self-tests on `windows-2025`.
- **Release** (`.github/workflows/release.yml`) runs when a `v*` tag is pushed. It builds all three installers (`RevDesk-macOS-*.dmg` + `.zip`, `RevDesk-Windows-x64-Setup-*.exe` + `.zip`, `RevDesk-Android-*.apk` + `revdesk-inputd`) and `SHA256SUMS.txt`. The version is taken from the tag:
  `CFBundleShortVersionString` and `versionName` = `X.Y.Z`, the build number and `versionCode` = the number of commits.

```bash
git tag -a v0.2.0 -m "RevDesk 0.2.0"
git push origin v0.2.0      # Actions builds and publishes the release
```

Release APKs are signed with the key from the repository secrets `ANDROID_KEYSTORE_BASE64`,
`ANDROID_KEYSTORE_PASSWORD`, and `ANDROID_KEY_ALIAS`. Keep a backup of the keystore: without the same
key, a new version cannot be installed over an old one. `RevDesk Camera` (the system extension) is not
included in release builds, because it needs a paid Apple Developer Program team.

## Repository layout

```text
mac-host/      Swift package: RevDeskCore (protocol, Annex-B, SPS rewrite), RevDeskHostLib (shared host runtime),
               RevDeskApp (menu bar app without Terminal), RevDeskHost (CLI),
               RevDeskVirtualDisplay (Obj-C CGVirtualDisplay shim), Drivers/RevDeskMic ("RevDesk Mic" audio driver),
               build-app.sh, build-dmg.sh, tools/, Tests/
windows-host/  C#/.NET 10 Windows host: TabMon.Core, TabMon.Host, TabMon.Windows, RevDesk.Desktop, TabMon.Cli,
               installer/RevDesk.iss (Inno Setup), tests/
android-app/   AndroidManifest.xml, res/, libs/ (zxing-core-3.5.4.jar), src/main (app), src/test (unit tests, smoke client),
               tools/ (decoder probe, touch probe, icon generator), build.sh, test.sh, smoke.sh
docs/          Design specs and implementation plans
```
