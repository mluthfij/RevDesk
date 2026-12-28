#!/usr/bin/env bash
# Plays a fake Bluetooth mouse + keyboard on the tablet (uinput, needs adb root) to test
# "Kontrol penuh Mac" end to end; see inputd/tests/fake_bt_input.c for the script. With the
# tablet streaming from a host started with --test-pattern, the host's log then shows the
# "mouse fisik …" and "keyboard fisik …" lines, and nothing moves on macOS.
set -euo pipefail
cd "$(dirname "$0")/.."
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK="${ANDROID_NDK:-$(ls -d "$SDK"/ndk/* 2>/dev/null | sort -V | tail -1)}"
CC="$NDK/toolchains/llvm/prebuilt/darwin-x86_64/bin/armv7a-linux-androideabi23-clang"
ADB="$SDK/platform-tools/adb"
mkdir -p build/inputd
"$CC" -O2 -Wall -Wextra -Werror -o build/inputd/fake-bt-input inputd/tests/fake_bt_input.c
"$ADB" root >/dev/null
"$ADB" wait-for-device
"$ADB" push build/inputd/fake-bt-input /data/local/tmp/revdesk-fake-bt-input >/dev/null
"$ADB" shell "chmod 755 /data/local/tmp/revdesk-fake-bt-input && /data/local/tmp/revdesk-fake-bt-input; rm -f /data/local/tmp/revdesk-fake-bt-input"
