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

SRC=src/main/java/com/revdesk/client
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
  "$SRC/HostDirectory.java" \
  "$SRC/DisplayPreset.java" \
  src/test/java/com/revdesk/client/ProtocolAndReassemblerTest.java \
  src/test/java/com/revdesk/client/ClientLoopbackTest.java \
  src/test/java/com/revdesk/client/TouchGesturesTest.java \
  src/test/java/com/revdesk/client/ImaAdpcmDecoderTest.java \
  src/test/java/com/revdesk/client/MicEncoderTest.java \
  src/test/java/com/revdesk/client/SavedHostsTest.java \
  src/test/java/com/revdesk/client/WebSocketStreamTest.java \
  src/test/java/com/revdesk/client/QrPayloadTest.java \
  src/test/java/com/revdesk/client/DevicePairingTest.java \
  src/test/java/com/revdesk/client/KeyboardPanTest.java \
  src/test/java/com/revdesk/client/BluetoothInputTest.java \
  src/test/java/com/revdesk/client/CameraProtocolTest.java \
  src/test/java/com/revdesk/client/RemoteProtocolTest.java \
  src/test/java/com/revdesk/client/MacKeyRowTest.java \
  src/test/java/com/revdesk/client/TerminalLayoutTest.java \
  src/test/java/com/revdesk/client/ClipboardTest.java \
  src/test/java/com/revdesk/client/HostDirectoryTest.java \
  src/test/java/com/revdesk/client/DisplayPresetTest.java

"$JAVA" -cp "$OUT" com.revdesk.client.ProtocolAndReassemblerTest
"$JAVA" -cp "$OUT" com.revdesk.client.ClientLoopbackTest
"$JAVA" -cp "$OUT" com.revdesk.client.TouchGesturesTest
"$JAVA" -cp "$OUT" com.revdesk.client.ImaAdpcmDecoderTest
"$JAVA" -cp "$OUT" com.revdesk.client.MicEncoderTest
"$JAVA" -cp "$OUT" com.revdesk.client.SavedHostsTest
"$JAVA" -cp "$OUT" com.revdesk.client.WebSocketStreamTest
"$JAVA" -cp "$OUT" com.revdesk.client.QrPayloadTest
"$JAVA" -cp "$OUT" com.revdesk.client.DevicePairingTest
"$JAVA" -cp "$OUT" com.revdesk.client.KeyboardPanTest
"$JAVA" -cp "$OUT" com.revdesk.client.BluetoothInputTest
"$JAVA" -cp "$OUT" com.revdesk.client.CameraProtocolTest
"$JAVA" -cp "$OUT" com.revdesk.client.RemoteProtocolTest
"$JAVA" -cp "$OUT" com.revdesk.client.MacKeyRowTest
"$JAVA" -cp "$OUT" com.revdesk.client.TerminalLayoutTest
"$JAVA" -cp "$OUT" com.revdesk.client.ClipboardTest
"$JAVA" -cp "$OUT" com.revdesk.client.HostDirectoryTest
"$JAVA" -cp "$OUT" com.revdesk.client.DisplayPresetTest
