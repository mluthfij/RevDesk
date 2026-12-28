#!/usr/bin/env bash
# Builds revdesk-inputd for the SM-T285 (armeabi-v7a, API 23) with the NDK, after running the
# pure core's test on the Mac. Output: android-app/build/inputd/revdesk-inputd
set -euo pipefail
cd "$(dirname "$0")"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK="${ANDROID_NDK:-$(ls -d "$SDK"/ndk/* 2>/dev/null | sort -V | tail -1)}"
HOST_TAG="$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64"   # darwin-x86_64 or linux-x86_64
CC="$NDK/toolchains/llvm/prebuilt/$HOST_TAG/bin/armv7a-linux-androideabi23-clang"
[[ -x "$CC" ]] || { echo "NDK clang tidak ditemukan: $CC" >&2; exit 1; }

OUT=../build/inputd
mkdir -p "$OUT"
cc -std=c99 -Wall -Wextra -Werror -o "$OUT/inputd_core_test" tests/inputd_core_test.c inputd_core.c
"$OUT/inputd_core_test"
"$CC" -std=gnu99 -O2 -Wall -Wextra -Werror -o "$OUT/revdesk-inputd" inputd.c inputd_core.c -llog
echo "revdesk-inputd siap: android-app/build/inputd/revdesk-inputd ($(wc -c < "$OUT/revdesk-inputd" | tr -d ' ') byte)"
