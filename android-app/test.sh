#!/usr/bin/env bash
# Compiles the platform-independent client classes (no android.* imports) with plain javac and
# runs the zero-dependency JVM test. No Gradle, no downloads.
set -euo pipefail

cd "$(dirname "$0")"
if [[ -z "${JAVA_HOME:-}" && -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]]; then
  export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
fi
JAVAC="${JAVA_HOME:+$JAVA_HOME/bin/}javac"
JAVA="${JAVA_HOME:+$JAVA_HOME/bin/}java"

SRC=src/main/java/com/tabmon/client
OUT=build/test-classes
rm -rf "$OUT"
mkdir -p "$OUT"

# Every class that does not touch android.* is compiled and exercised here.
"$JAVAC" --release 8 -Xlint:all -Xlint:-options -Werror -d "$OUT" \
  "$SRC/Protocol.java" \
  "$SRC/FrameReassembler.java" \
  "$SRC/ThreadConfigurator.java" \
  "$SRC/ControlClient.java" \
  "$SRC/WebSocketStream.java" \
  "$SRC/UdpVideoReceiver.java" \
  "$SRC/TouchGestures.java" \
  "$SRC/ImaAdpcmDecoder.java" \
  "$SRC/MicEncoder.java" \
  "$SRC/SavedHostsStore.java" \
  "$SRC/QrPayload.java" \
  "$SRC/DevicePairing.java" \
  "$SRC/PairedMacsStore.java" \
  "$SRC/KeyboardPan.java" \
  "$SRC/HardwareKeys.java" \
  "$SRC/MouseInput.java" \
  "$SRC/BluetoothKinds.java" \
  "$SRC/LinuxKeyboard.java" \
  "$SRC/InputdLines.java" \
  "$SRC/RemoteProtocol.java" \
  "$SRC/MacKeyRow.java" \
  "$SRC/TerminalLayout.java" \
  "$SRC/ClipboardSync.java" \
  src/test/java/com/tabmon/client/ProtocolAndReassemblerTest.java \
  src/test/java/com/tabmon/client/ClientLoopbackTest.java \
  src/test/java/com/tabmon/client/TouchGesturesTest.java \
  src/test/java/com/tabmon/client/ImaAdpcmDecoderTest.java \
  src/test/java/com/tabmon/client/MicEncoderTest.java \
  src/test/java/com/tabmon/client/SavedHostsTest.java \
  src/test/java/com/tabmon/client/WebSocketStreamTest.java \
  src/test/java/com/tabmon/client/QrPayloadTest.java \
  src/test/java/com/tabmon/client/DevicePairingTest.java \
  src/test/java/com/tabmon/client/KeyboardPanTest.java \
  src/test/java/com/tabmon/client/BluetoothInputTest.java \
  src/test/java/com/tabmon/client/CameraProtocolTest.java \
  src/test/java/com/tabmon/client/RemoteProtocolTest.java \
  src/test/java/com/tabmon/client/MacKeyRowTest.java \
  src/test/java/com/tabmon/client/TerminalLayoutTest.java \
  src/test/java/com/tabmon/client/ClipboardTest.java

"$JAVA" -cp "$OUT" com.tabmon.client.ProtocolAndReassemblerTest
"$JAVA" -cp "$OUT" com.tabmon.client.ClientLoopbackTest
"$JAVA" -cp "$OUT" com.tabmon.client.TouchGesturesTest
"$JAVA" -cp "$OUT" com.tabmon.client.ImaAdpcmDecoderTest
"$JAVA" -cp "$OUT" com.tabmon.client.MicEncoderTest
"$JAVA" -cp "$OUT" com.tabmon.client.SavedHostsTest
"$JAVA" -cp "$OUT" com.tabmon.client.WebSocketStreamTest
"$JAVA" -cp "$OUT" com.tabmon.client.QrPayloadTest
"$JAVA" -cp "$OUT" com.tabmon.client.DevicePairingTest
"$JAVA" -cp "$OUT" com.tabmon.client.KeyboardPanTest
"$JAVA" -cp "$OUT" com.tabmon.client.BluetoothInputTest
"$JAVA" -cp "$OUT" com.tabmon.client.CameraProtocolTest
"$JAVA" -cp "$OUT" com.tabmon.client.RemoteProtocolTest
"$JAVA" -cp "$OUT" com.tabmon.client.MacKeyRowTest
"$JAVA" -cp "$OUT" com.tabmon.client.TerminalLayoutTest
"$JAVA" -cp "$OUT" com.tabmon.client.ClipboardTest
