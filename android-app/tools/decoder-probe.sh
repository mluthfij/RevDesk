#!/usr/bin/env bash
# Checks how many frames the tablet's H.264 decoder holds back (see DecoderProbe.java).
#   bash android-app/tools/decoder-probe.sh [codec] [file.h264]
# Without a file it encodes a synthetic one with mac-host's encoder self-test (no screen capture).
# Pick the tablet with ANDROID_SERIAL when more than one device is attached.
set -euo pipefail
cd "$(dirname "$0")/.."
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
ANDROID_JAR="${ANDROID_JAR:-$SDK/platforms/android-35/android.jar}"
R8_JAR="${R8_JAR:-$SDK/cmdline-tools/latest/lib/r8.jar}"
ADB="$SDK/platform-tools/adb"
if [[ -z "${JAVA_HOME:-}" && -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]]; then
  export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
fi
[[ -n "${JAVA_HOME:-}" ]] && export PATH="$JAVA_HOME/bin:$PATH"

CODEC="${1:-OMX.sprd.h264.decoder}"
SAMPLE="${2:-}"
OUT=build/probe
rm -rf "$OUT"
mkdir -p "$OUT/classes" "$OUT/dex"

if [[ -z "$SAMPLE" ]]; then
  HOST_BIN=../mac-host/.build/release/revdesk-host
  [[ -x "$HOST_BIN" ]] || (cd ../mac-host && swift build -c release >/dev/null)
  SAMPLE="$OUT/sample.h264"
  "$HOST_BIN" --selftest-encode "$SAMPLE" >/dev/null
fi

javac --release 8 -encoding UTF-8 -Xlint:all -Xlint:-options -Werror -cp "$ANDROID_JAR" -d "$OUT/classes" tools/DecoderProbe.java
(cd "$OUT/classes" && jar cf ../classes.jar .)
java -cp "$R8_JAR" com.android.tools.r8.D8 --release --min-api 23 --lib "$ANDROID_JAR" --output "$OUT/dex" "$OUT/classes.jar"
(cd "$OUT/dex" && jar cf ../probe.jar classes.dex)

"$ADB" push "$OUT/probe.jar" /data/local/tmp/revdesk-probe.jar >/dev/null
"$ADB" push "$SAMPLE" /data/local/tmp/revdesk-probe.h264 >/dev/null
"$ADB" shell "CLASSPATH=/data/local/tmp/revdesk-probe.jar app_process / DecoderProbe /data/local/tmp/revdesk-probe.h264 $CODEC step 8 300"
"$ADB" shell rm -f /data/local/tmp/revdesk-probe.jar /data/local/tmp/revdesk-probe.h264
