## Download

| File | For |
|---|---|
| `RevDesk-macOS-*.zip` | Apple Silicon Macs (M1 or later) running macOS 14 or later. Includes the `RevDesk.app` menu bar app. |
| `RevDesk-Windows-x64-Setup-*.exe` | Windows 10 21H2 or later (x64). Installs the RevDesk desktop host. |
| `RevDesk-Windows-x64-*.zip` | Portable Windows host; extract the ZIP and run `RevDesk.exe`. |
| `RevDesk-Android-*.apk` | Tablets running Android 6.0 or later. Built for the Samsung SM-T285. |
| `revdesk-inputd` | Optional for rooted tablets. Enables full Mac control with a Bluetooth keyboard and mouse paired to the tablet. See the README. |
| `SHA256SUMS.txt` | Checksums for verifying downloads. |

**Mac:** Extract the ZIP and move `RevDesk.app` to Applications. The app has yet to be notarized by Apple, so macOS blocks it on first launch. Open System Settings → Privacy & Security and click **Open Anyway**. Grant Screen Recording and Accessibility permissions again each time you install a new version.

**Windows:** Run the installer and open RevDesk Host from the Start Menu. The installer is not digitally signed, so Windows SmartScreen may show a warning. The Windows host supports cursor, touch, keyboard, Windows gestures, extended display capture (virtual display creation requires an IddCx driver such as MttVDD or Parsec VDD), system audio loopback, and tablet microphone routing (via a virtual audio cable such as VB-CABLE). Camera and remote terminal are not yet available.

**Tablet:** Install the APK with `adb install -r RevDesk-Android-*.apk` or open it on the tablet. The app now opens to a minimal Pair & Clients hub (auto-connect is off by default; turn it on in Clients if desired) with host status badges, rename/remove controls, a sidebar context menu, and a separate Settings tab. The APK is signed with the RevDesk release key. If you previously installed a build you signed yourself, uninstall it first.

## Changes
