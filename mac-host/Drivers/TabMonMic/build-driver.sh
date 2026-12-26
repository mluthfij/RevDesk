#!/usr/bin/env bash
# Builds TabMonMic.driver (CoreAudio HAL plug-in) into mac-host/build/TabMonMic.driver.
# Usage: build-driver.sh [output-dir]
set -euo pipefail
cd "$(dirname "$0")"

OUT_DIR="${1:-$PWD/../../build}"
BUNDLE="$OUT_DIR/TabMonMic.driver"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
cp Info.plist "$BUNDLE/Contents/Info.plist"
clang -O2 -Wall -Wextra -Werror -bundle \
  -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
  -framework CoreAudio -framework CoreFoundation \
  -o "$BUNDLE/Contents/MacOS/TabMonMic" TabMonMic.c

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
fi
codesign --force --sign "${SIGN_IDENTITY:--}" "$BUNDLE"
echo "Driver siap: $BUNDLE"
