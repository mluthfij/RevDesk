# "Control Full" mode: mouse & keyboard Bluetooth tablet controls the entire Mac — Plan

> Status: **plan, not executed.** (2026-12-25) Waiting for user approval.

**Goal:** As long as the Bluetooth mouse or keyboard is connected to the tablet and the streaming tablet, the device
control **all Mac** (MacBook screen and RevDesk screen), like a mouse plugged straight into Mac.
Trackpad and Mac keyboard are still working. **one cursor**, which is the macOS cursor: none
Android arrows and no second cursor.

## Why isn't fashion working yet?

Ever since the `4919b48` commit, the Bluetooth mouse worked ****: Android arrow position on the tablet screen mapped out.
to screen RevDesk.

- The Android arrow hits the edge of the tablet, so the Mac cursor can't go out to the MacBook screen.
- Android 7 (API 25) does not have a new capture pointer, which is in API 26. The usual application cannot
  Got a relatively infinite mouse move, and couldn't move the Android arrow.
- Android 7 has taken away ⌘/Windows + caps (e. g. ⌘C. Open Contacts) before the application receives them. This is the reason
  default tukar Ctrl ↔ ⌘ sekarang.

## Core idea: read mouse/keyboard directly from kernel, then "grab"

At 2026-12-25 it proved that the Bluetooth mouse appeared as `/dev/input/event7` ("BT5.1 Mouse") after
repair `/dev/uhid`This division evdev gives raw data, which is `REL_X/REL_Y`, keys, wheels, and key codes
Linux keyboard. This data is relative and without edges.

With `ioctl(EVIOCGRAB)`, Android **stop accepting** the device was during thegrab.
- Android's arrow disappeared by itself, so the cursor is left with one;
- no Android shortcuts to capture ◯ + letters;
- Right click is no longer Back.

Regular applications may not open `/dev/input/*` (`root:input 0660`). Because it's used **daemon kecil**
Root via ADB is active, and `/system/etc/init/` is on.
Used for repairs uhid.

```text
BT mouse/keyboard ──► /dev/input/eventN ──► revdesk-inputd (init service, grup input)
                                                 │  EVIOCGRAB only when requested
                                                 — LocalSocket "@revdesk-input" (abstract, only uid RevDesk applications)
                                          RevDesk app (MainActivity)
                                                 │  ControlClient (preserved TCP/UDP connection)
                                                 ▼
                                          Mac host: InputInjector CGEvent at current macOS cursor position
```

### One cursor, two sources
- Host always read the actual macOS cursor position, then add a Bluetooth delta mouse. Logic
  this already exists for trackpad mode (`moveRelative` + `currentCursor`). If the Mac trackpad shifts the cursor,
  Bluetooth mouse proceeds from that position, and vice versa. There is only one cursor, which belongs to macOS.
- On RevDesk's screen, the cursor looks because ScreenCaptureKit recorded it (`showsCursor`No Android arrows.
  It once appeared because the device was ingrab.
- ** Mac** key (old feature) remains optional. If locked, Mac trackpad is dead and only Bluetooth mouse
  The defaults are unlocked, as requested, that the Mac can still move.

### When the grab is active
- Grab active **only on streaming** and mode **Full Mac control.** on (default on if daemon is on
  available).
- If not streaming, the application is paused, the socket breaks up, or the application crashes, the daemon immediately releases the grab.
  Grab is also automatically released when the fd is closed.
  Never "lost" mouse.
- Without daemons (e.g. ROM or other installed), the application uses the current absolute mode.

## Tugas

### Task 1 — Protocol: Raw mouse movement (TDD, Swift + Java)
- New `INPUT_MOUSE_REL` (0x1D), tablet → host: `[dx:i16][dy:i16][buttons:u8][wheelV:i8][wheelH:i8]`.
  The units *count* raw mouse (not screen fragments), and `buttons` = left / right / middle / side.
- Bit `CAP_MOUSE_REL` (1<<6) / `FEATURE_MOUSE_REL` (1<<2). New tablet sends this message after host
  advertised the feature, so the old host didn't break up.
- Same Golden vector at `ProtocolTests.swift` and `BluetoothInputTest.java`.

### Task 2 — Host: Relative mouse across Mac
- `InputInjector.mouseRelative(_:)`:
  - position=macOS cursor is now (`CGEvent(source:nil).location`) + delta that's been broken;
  - Pinned into all online screens combined (`onlineDisplayBounds`, already exists), so the cursor is free
    switch between screen MacBook and RevDesk ;
  - Sending. `mouseMoved` / `leftMouseDragged` with `mouseEventDeltaX/Y` fill, for games and applications
    3D also received delta.
- Acceleration follows the macOS curve (`com.apple.mouse.scaling` reads from defaults), with the fallback curve
  The curve is pure function at `RevDeskCore` to be tested.
- Button pressed and released **at current cursor position**: left, right, and middle click (`otherMouseDown`,
  new). Double click using existing `ClickCounter`.
- Roda mouse: `scrollWheel` discrete (`units: .line`, without phase).
  Applying the natural scrolling suit to the mouse, no longer forced the direction of touch.
- When the session ends, `reset()` releases the pending mouse keys (same as keyboard keys).

### Task 3 — Daemon `revdesk-inputd` (on the tablet)
- **Native C**, built with installed NDK r27 (`armeabi-v7a`, c.20 KB), because it needs `ioctl`
  and `inotify`Source on `android-app/inputd/`, built by `build.sh` or separate scripts.
- Responsibilities:
  - monitor `/dev/input` (inotify) and select Bluetooth/USB device which mouse (`REL_X`) or keyboard
    (`KEY_A`…);
  - touchscreen, `sec_touchkey`, `sci-keypad`, and sensor never touched. Device filtered
    According to `bus == BUS_BLUETOOTH/BUS_USB`, because uhid reported the original bus;
  - Open up. `@revdesk-input` (LocalSocket abstract). Only the application uids `com.revdesk.client` accepted
    (`SO_PEERCRED`);
  - command of application: `GRAB on/off` and `LIST` (name + type device). Event was sent to an application within
    batch per `SYN_REPORT`: delta mouse, key, wheel and keyboard code Linux + down/up/repeet;
  - Socket break means grab released.
- Installed through. `init` (`/system/etc/init/revdesk-inputd.rc`: `service revdesk-inputd /system/bin/revdesk-inputd`,
  `user system`, `group input`, `class late_start`), with repairs uhid. `android-app/tools/install-inputd.sh`
  run `adb root` → remount → copy → `start revdesk-inputd`, and also have orders `--uninstall`.

### Task 4 — Application: using daemon
- `InputDaemonClient` (LocalSocket, thread itself, connect): `available()`, `setGrab(bool)` , and
  callback event to main thread.
- `MainActivity`:
  - when streaming + hosts have `FEATURE_MOUSE_REL` + toggle enabled, send `GRAB on`;
  - mouse event forwarded as `sendMouseRel` ;
  - keyboard event forwarded as existing `INPUT_HARDWARE_KEY`, with new table ** Linux code → kVK **
    (`HardwareKeys.macKeyCodeFromLinux`, pure and tested)
    Arrested, no longer of the meta state Android;
  - when `onPause` / `stopStreaming` / window lost focus, send `GRAB off`;
  - Swapping Ctrl ↔ ⌘ is **off** by default in this mode because Android no longer intercepts those shortcuts.
- Bluetooth screen got section **Full Mac control.**:
  - daemon status ("active"/"not yet installed — run install-inputd.sh");
  - toggle **Mouse & Bluetooth keyboard controls all Macs**;
  - the device list reads daemon.
- HUD: small label `BT: Full Mac control` / `BT: tablet screen` to make the active mode clear.

### Task 5 — Test & documentation
- Unit: curve accelerator, Linux table → kVK, encode/decode `INPUT_MOUSE_REL`, and parser batch event daemon
  (pure part at C tested at Mac with `clang`, or Java)
- End-to-end at SM-T285 with host `--test-pattern`. Host log must show relative movement, click on
  The original cursor, wheel, and ⌘C without opening contact. `getevent` also need to show the device at-grab
  Androids don't accept events.
- Test by user on original Mac:
  - The cursor moves smoothly from screen RevDesk to screen MacBook and back;
  - Mac trackpads keep moving the same cursor;
  - Tablet screens have only one cursor;
  - The natural scrolling mouse follows the Mac suit.
- README: The **Control section is full of Mac**, the way the daemon tides, the way it releases, and the limits.

## Risks & open decisions
1. **Daemon needs root once installed**, via already active ADB root. Once installed, root ADB may be
   If ROM is reflashed, daemon must be reinstalled.
2. Wi-Fi mouse movement adds tissue latency (usually 5 JU30 ms, sometimes spike to ~200 ms)
   while AWDL is active). USB cable mode is much smoother. To absorb the surge, hosts combine
   The delta's coming piled up into one motion.
3. If the tablet is not streaming, the mouse again controls the tablet only. Controlling the Mac without streaming
   (tables only as "bridges") **no.** including this plan, but it could be the next step because
   Same track.
4. Simplest alternative without root: attach mouse directly to Mac. One cursor and all Mac
   It can be controlled, but the mouse isn't using the tablet at all.
