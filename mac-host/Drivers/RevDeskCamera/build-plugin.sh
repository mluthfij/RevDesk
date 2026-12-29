#!/usr/bin/env bash
# Builds RevDeskCamera.plugin (CoreMediaIO DAL plug-in) into mac-host/build/RevDeskCamera.plugin.
# Usage: build-plugin.sh [output-dir]
set -euo pipefail
cd "$(dirname "$0")"

OUT_DIR="${1:-$PWD/../../build}"
BUNDLE="$OUT_DIR/RevDeskCamera.plugin"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
cp Info.plist "$BUNDLE/Contents/Info.plist"
# The DAL API is deprecated by design: Camera Extensions replace it but need a paid team.
clang -O2 -Wall -Wextra -Werror -Wno-deprecated-declarations -bundle \
  -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
  -framework CoreFoundation -framework CoreMedia -framework CoreMediaIO -framework CoreVideo \
  -o "$BUNDLE/Contents/MacOS/RevDeskCamera" RevDeskCameraDAL.c

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
fi
codesign --force --sign "${SIGN_IDENTITY:--}" "$BUNDLE"
echo "Plug-in ready: $BUNDLE"
