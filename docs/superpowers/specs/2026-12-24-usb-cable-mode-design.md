# USB Wire Mode Design (`adb reverse`) Sub-project 1

**Date:** 2026-12-24
**Status:** Approved and implemented
**Scope:** Add a USB cable connection without changing mode behavior `LAN`, `Remote/VPN`, `Cloudflare Tunnel (WSS)`, or old QR.

## 1. Destination & Limitation

- Provides a full second screen connection (`1280×800@60`, audio, touch, virtual keyboard) when there is no Wi-Fi/router or when it wants a 2.4 GHz/AWDL free latency.
- Maintaining v1 protocol in existence, authentication **HMAC-SHA256 PIN**, `AuthRateLimiter`, and tablet 1 limit is active.
- Unchanged previous connection function:
  - `RemotePolicy.forMode(remote: false)` fixed `96 KB` inflight / `4 s` timeout for LAN.
  - `RemotePolicy.forMode(remote: true)` fixed `192 KB` inflight / `12 s` timeout for VPN/WSS.
  - Listener Bonjour, TCP LAN, UDP, and WebSocket loopback `127.0.0.1:47911` remain unchanged.
  - QR mode `lan`, `remote`, and `wss` it hasn't changed.

## 2. Architecture

```text
SM-T285 (RevDesk APK)                           MacBook (RevDesk.app / revdesk-host)
  └─ 127.0.0.1:47910 (TCP v1) ── USB/adb ──►     └─ ControlServer :47910 (NWListener)
                                                    └─ UsbBridgeManager (adb reverse)
```

- `UsbBridgeManager` (sepola with `CloudflareTunnelManager`) search `adb` of `$ANDROID_HOME`, `$ANDROID_SDK_ROOT`, `~/Library/Android/sdk/platform-tools/adb`, `/opt/homebrew/bin/adb`, `/usr/local/bin/adb`, and `PATH`.
- Polling every `3 s` on a background queue:
  1. `adb devices -l` → pure parsers `UsbConfig.parseAdbDevices` & `UsbConfig.selectDevice`.
  2. If exactly 1 device online, use it. If >1 device is online, select automatically only when exactly 1 modeled device `SM_T285`/`SM-T285`; besides report `multipleDevices` (or use `--usb-serial`).
  3. Verify `adb -s <serial> reverse --list`; bila mapping `tcp:<port> tcp:<port>` nothing yet, run. `adb -s <serial> reverse tcp:<port> tcp:<port>`.
  4. When stopped, run `adb -s <serial> reverse --remove tcp:<port>` with a short timeout (`1.5 s`) so that the shutdown never hangs.
- `ControlServer` apply `RemotePolicy.forLoopbackTcp()` (`256 KB` video inflight, `272 KB` audio inflight, timeout `4 s`, rate limit `5/30 s`) only for non-WebSocket clients from loopback addresses (`127.0.0.1` / `::1`).

## 3. & QR Interface

- **Mac `RevDesk.app`:**
  - Switch **USB cable (adb reverse)** (default off, stored in `UserDefaults`, can only be changed when the host stops).
  - Status line **USB** while USB mode is active (`Waiting for tablet USB cable…`, `Allow USB debugging on the tablet`, `Multiple adb devices detected`, `Ready · SM-T285 (127.0.0.1:47910)`, or error).
  - Segmen QR **`USB`** appears at `usbState == .ready` (`revdesk://connect?mode=usb&host=127.0.0.1&port=<port>&secret=<pin>`).
- **Mac CLI (`revdesk-host`):** flag `--usb` and `--usb-serial <serial>`.
- **Android (`SM-T285`):**
  - Fast button **USB cable** it's next to **Scan QR** fill `127.0.0.1`, port `47910`, `remote = false`, `TCP`, `60 fps`Then focus on the PIN column.
  - Parser `QrPayload.MODE_USB` accepts loopback host only and validates PIN/secret like LAN mode.
  - `syncEndpointMode` locks transport to `TCP` (disabled radio `UDP`) for non-WebSocket loopback hosts and display notes `USB cable: direct TCP over adb reverse`.

## 4. Verify

- Unit test Swift (`UsbCableTests`): `isLoopbackHost`, isolation `RemotePolicy` (`lan`, `remote`, `loopback`), `QrPayload.Mode.usb`, `UsbConfig.parseAdbDevices`, `selectDevice`, and `hasReverseMapping`.
- Unit test Java (`QrPayloadTest`): decode `mode=usb` and reject non-loopback host for `mode=usb`.
- SM-T285 live testing (waits for USB cables to be re-plugged): `adb reverse` extraction/streaming `1280×800@60` + audio touch, and cable cache.

## 5. Follow-up (subproject 2)

- ** Bluetooth mode (Trackpad + Keyboard + Auto-filing only, ** is designed as a separate spec after this USB mode is verified.
