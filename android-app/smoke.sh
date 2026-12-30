#!/usr/bin/env bash
# Connects to a running revdesk-host from this computer using the app's own networking classes and
# reports handshake, RTT, frames and bitrate. Handy for checking the Mac side without the tablet.
#   bash android-app/smoke.sh <host> [port] [pin] [seconds] [udp|tcp] [out.h264]
set -euo pipefail
cd "$(dirname "$0")"
if [[ -z "${JAVA_HOME:-}" && -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]]; then
  export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
fi
JAVAC="${JAVA_HOME:+$JAVA_HOME/bin/}javac"
JAVA="${JAVA_HOME:+$JAVA_HOME/bin/}java"

HOST="${1:?usage: smoke.sh <host> [port] [pin] [seconds] [udp|tcp] [out.h264]}"
PORT="${2:-47910}"
PIN="${3:-}"
if [[ -z "$PIN" ]]; then
  read -rsp "PIN from the Mac terminal: " PIN
  echo
fi

SRC=src/main/java/com/revdesk/client
OUT=build/smoke-classes
rm -rf "$OUT"
mkdir -p "$OUT"
"$JAVAC" --release 8 -Xlint:-options -d "$OUT" "$SRC/Protocol.java" "$SRC/FrameReassembler.java" \
  "$SRC/ThreadConfigurator.java" "$SRC/ControlClient.java" "$SRC/UdpVideoReceiver.java" \
  "$SRC/DevicePairing.java" "$SRC/WebSocketStream.java" \
  src/test/java/com/revdesk/client/DesktopSmokeClient.java
exec "$JAVA" -cp "$OUT" com.revdesk.client.DesktopSmokeClient "$HOST" "$PORT" "$PIN" "${4:-10}" "${5:-udp}" ${6:+"$6"}
