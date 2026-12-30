#!/usr/bin/env bash
# Builds a drag-to-Applications macOS installer: mac-host/build/RevDesk-macOS-<version>.dmg.
# Set SKIP_BUILD=1 when mac-host/build/RevDesk.app has already been built by build-app.sh.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="RevDesk"
OUT_DIR="build"
APP_BUNDLE="$OUT_DIR/$APP_NAME.app"
VERSION="${REVDESK_VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
DMG_PATH="$OUT_DIR/RevDesk-macOS-${VERSION}.dmg"

if [[ "${SKIP_BUILD:-0}" != "1" || ! -d "$APP_BUNDLE" ]]; then
  ./build-app.sh
fi

[[ -d "$APP_BUNDLE" ]] || { echo "App bundle not found: $APP_BUNDLE" >&2; exit 1; }

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/revdesk-dmg.XXXXXX")"
MOUNT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/revdesk-dmg-mnt.XXXXXX")"
MOUNTED=0

cleanup() {
  if [[ "$MOUNTED" -eq 1 ]]; then
    hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet || true
  fi
  rm -rf "$STAGE" "$MOUNT_DIR"
}
trap cleanup EXIT

echo "[1/3] Stage $APP_NAME.app + Applications symlink"
ditto "$APP_BUNDLE" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"

echo "[2/3] Create $DMG_PATH"
rm -f "$DMG_PATH"
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null

echo "[3/3] Verify $DMG_PATH"
hdiutil verify "$DMG_PATH" >/dev/null
hdiutil attach "$DMG_PATH" -mountpoint "$MOUNT_DIR" -nobrowse -readonly -noverify -quiet
MOUNTED=1
[[ -x "$MOUNT_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME" ]] || { echo "DMG missing executable" >&2; exit 1; }
[[ -L "$MOUNT_DIR/Applications" ]] || { echo "DMG missing Applications symlink" >&2; exit 1; }
hdiutil detach "$MOUNT_DIR" -quiet
MOUNTED=0

echo ""
echo "DMG ready: mac-host/$DMG_PATH ($(du -h "$DMG_PATH" | cut -f1 | tr -d ' '))"
