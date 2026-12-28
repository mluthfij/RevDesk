#!/usr/bin/env bash
# Builds mac-host/build/RevDesk.app (native menu bar app, no Terminal window).
# Override signing identity via SIGN_IDENTITY env var; otherwise uses the first valid
# Apple Development certificate so macOS preserves TCC permissions across rebuilds.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="RevDesk"
BUNDLE_ID="com.revdesk.host"
OUT_DIR="build"
APP_BUNDLE="$OUT_DIR/$APP_NAME.app"
ICONSET="$OUT_DIR/AppIcon.iconset"
# Version from REVDESK_VERSION (the release workflow passes the tag), else the latest tag.
VERSION="${REVDESK_VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
BUILD_NUMBER="${REVDESK_BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"

echo "[1/4] swift build -c release (RevDeskApp $VERSION, build $BUILD_NUMBER)"
swift build -c release --product RevDeskApp

echo "[2/4] Assemble $APP_BUNDLE"
rm -rf "$APP_BUNDLE" "$ICONSET"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp .build/release/RevDeskApp "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>id</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_NAME</string>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>RevDesk membutuhkan akses jaringan lokal untuk mengirim video layar kedua ke tablet SM-T285 lewat Wi-Fi.</string>
  <key>NSCameraUsageDescription</key>
  <string>RevDesk mengirim kamera tablet ke "RevDesk Camera" agar bisa dipakai sebagai webcam di Discord, Zoom, dan FaceTime.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_revdesk._tcp</string>
  </array>
</dict>
</plist>
EOF

echo "[3/4] Generate AppIcon.icns"
python3 tools/make_app_icon.py "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

echo "[3b/4] Build RevDesk Mic driver (installed from the menu when the mic service is turned on)"
Drivers/RevDeskMic/build-driver.sh "$PWD/$APP_BUNDLE/Contents/Resources"

echo "[3b2/4] Build RevDesk Camera DAL plug-in (installed from the menu when the camera service is turned on)"
Drivers/RevDeskCamera/build-plugin.sh "$PWD/$APP_BUNDLE/Contents/Resources"

echo "[3c/4] RevDesk Camera (camera extension; needs a paid Apple Developer Program team)"
# A system extension is signed with a provisioning profile that Personal Teams cannot get. The
# first paid team Xcode knows is used (override with REVDESK_TEAM); without one RevDesk is built
# without the extension and the tablet camera only shows in its "Kamera Tablet" window.
APP_ENTITLEMENTS=""
TEAM="${REVDESK_TEAM:-$(defaults export com.apple.dt.Xcode - 2>/dev/null | python3 -c '
import plistlib, sys
teams = plistlib.loads(sys.stdin.buffer.read()).get("IDEProvisioningTeamByIdentifier", {})
paid = [t["teamID"] for ts in teams.values() for t in ts if not t.get("isFreeProvisioningTeam")]
print(paid[0] if paid else "")' 2>/dev/null || true)}"
if [[ "${REVDESK_CAMERA:-1}" == "0" ]]; then
  echo "  dilewati (REVDESK_CAMERA=0)"
elif [[ -z "$TEAM" ]]; then
  echo "  dilewati: Xcode belum punya tim Apple Developer Program berbayar (Personal Team tidak boleh System Extension)"
elif ! command -v xcodegen >/dev/null; then
  echo "  dilewati: xcodegen tidak ada (brew install xcodegen)"
else
  CAMERA_DD="$OUT_DIR/camera-dd"
  (cd CameraExtension && xcodegen generate -q)
  if xcodebuild -project CameraExtension/RevDeskCamera.xcodeproj -scheme RevDeskCameraHost -configuration Release \
      -derivedDataPath "$CAMERA_DD" -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" \
      CURRENT_PROJECT_VERSION="$BUILD_NUMBER" build >"$OUT_DIR/camera-build.log" 2>&1; then
    HOST_APP="$CAMERA_DD/Build/Products/Release/RevDesk.app"
    mkdir -p "$APP_BUNDLE/Contents/Library/SystemExtensions"
    cp -R "$HOST_APP/Contents/Library/SystemExtensions/com.revdesk.host.camera.systemextension" \
      "$APP_BUNDLE/Contents/Library/SystemExtensions/"
    cp "$HOST_APP/Contents/embedded.provisionprofile" "$APP_BUNDLE/Contents/embedded.provisionprofile"
    APP_ENTITLEMENTS="$OUT_DIR/RevDesk.entitlements"
    codesign -d --entitlements - --xml "$HOST_APP" >"$APP_ENTITLEMENTS" 2>/dev/null
    # Sign RevDesk with the identity that matches the profile Xcode fetched.
    SIGN_IDENTITY="${SIGN_IDENTITY:-$(codesign -dvv "$HOST_APP" 2>&1 | sed -n 's/^Authority=\(Apple Development:.*\)$/\1/p' | head -n 1)}"
    echo "  disertakan (tim $TEAM)"
  else
    grep -m 1 "error:" "$OUT_DIR/camera-build.log" | sed 's/^.*error: /  gagal: /' || true
    echo "  RevDesk dibangun tanpa RevDesk Camera; log: mac-host/$OUT_DIR/camera-build.log"
  fi
fi

echo "[4/4] Code sign $APP_BUNDLE"
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
fi
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "  signing with Apple Development identity"
  codesign --force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" \
    ${APP_ENTITLEMENTS:+--entitlements "$APP_ENTITLEMENTS"} "$APP_BUNDLE"
else
  echo "  no Apple Development cert found; using ad-hoc signature"
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
fi
codesign --verify --verbose "$APP_BUNDLE"

echo ""
echo "App siap: mac-host/$APP_BUNDLE"
echo "Buka:     open mac-host/$APP_BUNDLE"
echo "Pasang:   cp -R mac-host/$APP_BUNDLE /Applications/   (RevDesk Camera hanya terpasang dari /Applications)"
