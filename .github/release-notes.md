## Download

| File | For |
|---|---|
| `RevDesk-macOS-*.zip` | Apple Silicon Macs (M1 or later) running macOS 14 or later. Includes the `RevDesk.app` menu bar app. |
| `RevDesk-Android-*.apk` | Tablets running Android 6.0 or later. Built for the Samsung SM-T285. |
| `revdesk-inputd` | Optional for rooted tablets. Enables full Mac control with a Bluetooth keyboard and mouse paired to the tablet. See the README. |
| `SHA256SUMS.txt` | Checksums for verifying downloads. |

**Mac:** Extract the ZIP and move `RevDesk.app` to Applications. The app has yet to be notarized by Apple, so macOS blocks it on first launch. Open System Settings → Privacy & Security and click **Open Anyway**. Grant Screen Recording and Accessibility permissions again each time you install a new version.

**Tablet:** Install the APK with `adb install -r RevDesk-Android-*.apk` or open it on the tablet. The APK is signed with the RevDesk release key. If you previously installed a build you signed yourself, uninstall it first.

## Changes
