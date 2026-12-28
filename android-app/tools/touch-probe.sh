#!/usr/bin/env bash
# Plays gestures on the tablet as real touchscreen events, several fingers included (double tap,
# two-finger tap, scroll, flick, pinch, three-finger tap); see TouchProbe.java.
#   bash android-app/tools/touch-probe.sh [dtap|tap2|tap3|scroll|flick|pinch|all|tap:X,Y|scroll:Y,DY|swipe3:DX,DY,MS,HOLD|wheel:X,Y,N|rclick:X,Y|combo]
# To check them end to end without touching macOS: run the host with --test-pattern, connect the
# tablet to it, run this, and read the host's log ("Sentuhan (uji, ...)" lines).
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

OUT=build/touch-probe
rm -rf "$OUT"
mkdir -p "$OUT/classes" "$OUT/dex"
javac --release 8 -encoding UTF-8 -Xlint:all -Xlint:-options -Werror -cp "$ANDROID_JAR" -d "$OUT/classes" tools/TouchProbe.java
(cd "$OUT/classes" && jar cf ../classes.jar .)
java -cp "$R8_JAR" com.android.tools.r8.D8 --release --min-api 23 --lib "$ANDROID_JAR" --output "$OUT/dex" "$OUT/classes.jar"
(cd "$OUT/dex" && jar cf ../probe.jar classes.dex)

"$ADB" push "$OUT/probe.jar" /data/local/tmp/revdesk-touch-probe.jar >/dev/null
"$ADB" shell "CLASSPATH=/data/local/tmp/revdesk-touch-probe.jar app_process / TouchProbe ${1:-all}"
"$ADB" shell rm -f /data/local/tmp/revdesk-touch-probe.jar
