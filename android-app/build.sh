#!/usr/bin/env bash
# Builds a signed APK with the Android SDK command-line tools only: no Gradle, no downloads.
#   aapt2 (resources + R.java) -> javac --release 8 -> d8 -> zip -> zipalign -> apksigner
# Output: build/RevDesk-SM-T285.apk
set -euo pipefail
cd "$(dirname "$0")"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
BUILD_TOOLS="${BUILD_TOOLS:-$SDK/build-tools/34.0.0}"
ANDROID_JAR="${ANDROID_JAR:-$SDK/platforms/android-35/android.jar}"
# Version from REVDESK_VERSION (the release workflow passes the tag), else the latest tag.
# The version code counts commits, so every newer build installs over an older one.
VERSION="${REVDESK_VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.0.0}"
BUILD_NUMBER="${REVDESK_BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
if [[ -z "${JAVA_HOME:-}" && -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]]; then
  export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
fi
[[ -n "${JAVA_HOME:-}" ]] && export PATH="$JAVA_HOME/bin:$PATH"
# build-tools 34's D8 (8.2) crashes on the MethodParameters attribute that javac 21+ writes for
# inner-class constructors; the D8 9.x shipped with cmdline-tools reads it fine.
R8_JAR="${R8_JAR:-$SDK/cmdline-tools/latest/lib/r8.jar}"
KEYSTORE="${KEYSTORE:-$HOME/.android/debug.keystore}"
KEY_ALIAS="${KEY_ALIAS:-androiddebugkey}"
KEY_PASS="${KEY_PASS:-android}"
ZXING_JAR="libs/zxing-core-3.5.4.jar"

for tool in aapt2 zipalign apksigner; do
  [[ -x "$BUILD_TOOLS/$tool" ]] || { echo "Tidak ditemukan: $BUILD_TOOLS/$tool" >&2; exit 1; }
done
[[ -f "$ANDROID_JAR" ]] || { echo "Tidak ditemukan: $ANDROID_JAR" >&2; exit 1; }
[[ -f "$ZXING_JAR" ]] || { echo "Tidak ditemukan: $ZXING_JAR" >&2; exit 1; }
command -v javac >/dev/null || { echo "javac tidak ditemukan (set JAVA_HOME)" >&2; exit 1; }
if [[ -f "$R8_JAR" ]]; then
  D8=(java -cp "$R8_JAR" com.android.tools.r8.D8)
else
  D8=("$BUILD_TOOLS/d8")
fi

OUT=build
APK="$OUT/RevDesk-SM-T285.apk"
rm -rf "$OUT/res" "$OUT/gen" "$OUT/classes" "$OUT/dex" "$OUT/unsigned.apk" "$OUT/aligned.apk" "$APK"
mkdir -p "$OUT/res" "$OUT/gen" "$OUT/classes" "$OUT/dex"

echo "[1/6] aapt2: resources (versi $VERSION, build $BUILD_NUMBER)"
"$BUILD_TOOLS/aapt2" compile --dir res -o "$OUT/res/resources.zip"
"$BUILD_TOOLS/aapt2" link -o "$OUT/unsigned.apk" -I "$ANDROID_JAR" --manifest AndroidManifest.xml \
  --min-sdk-version 23 --target-sdk-version 35 --version-name "$VERSION" --version-code "$BUILD_NUMBER" \
  --replace-version --java "$OUT/gen" "$OUT/res/resources.zip"

echo "[2/6] javac --release 8"
# Vendored third-party code (Termux's terminal emulator) first, without the app's strict lint.
find third_party/termux -name '*.java' > "$OUT/third-party.txt"
javac --release 8 -encoding UTF-8 -nowarn -Xlint:none -cp "$ANDROID_JAR" -d "$OUT/classes" @"$OUT/third-party.txt"
find src/main/java "$OUT/gen" -name '*.java' > "$OUT/sources.txt"
javac --release 8 -encoding UTF-8 -Xlint:all -Xlint:-options -Werror -cp "$ANDROID_JAR:$ZXING_JAR:$OUT/classes" \
  -d "$OUT/classes" @"$OUT/sources.txt"

echo "[3/6] d8"
jar cf "$OUT/classes.jar" -C "$OUT/classes" .
"${D8[@]}" --release --min-api 23 --lib "$ANDROID_JAR" --output "$OUT/dex" "$OUT/classes.jar" "$ZXING_JAR"

echo "[4/6] package"
(cd "$OUT/dex" && zip -q -X ../unsigned.apk classes.dex)

echo "[5/6] zipalign"
"$BUILD_TOOLS/zipalign" -f -p 4 "$OUT/unsigned.apk" "$OUT/aligned.apk"

echo "[6/6] apksigner"
if [[ ! -f "$KEYSTORE" ]]; then
  echo "Membuat debug keystore di $KEYSTORE"
  mkdir -p "$(dirname "$KEYSTORE")"
  keytool -genkeypair -keystore "$KEYSTORE" -alias "$KEY_ALIAS" -storepass "$KEY_PASS" -keypass "$KEY_PASS" \
    -dname "CN=Android Debug,O=Android,C=US" -keyalg RSA -keysize 2048 -validity 10000 >/dev/null
fi
# JDK 22+ prints native-access warnings for apksigner's bundled Conscrypt; they are harmless.
"$BUILD_TOOLS/apksigner" sign --ks "$KEYSTORE" --ks-key-alias "$KEY_ALIAS" \
  --ks-pass "pass:$KEY_PASS" --key-pass "pass:$KEY_PASS" --out "$APK" "$OUT/aligned.apk" 2>&1 \
  | { grep -v -e '^WARNING: ' -e '^$' || true; }
"$BUILD_TOOLS/apksigner" verify --verbose "$APK" 2>&1 | { grep -E "Verifies|v[123] scheme" || true; }
rm -f "$OUT/unsigned.apk" "$OUT/aligned.apk" "$APK.idsig"

echo
echo "APK siap: android-app/$APK ($(du -h "$APK" | cut -f1 | tr -d ' '))"
echo "Pasang:   ~/Library/Android/sdk/platform-tools/adb install -r android-app/$APK"
