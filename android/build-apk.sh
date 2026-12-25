#!/usr/bin/env bash
# Build the btether Android v0 debug APK: Java glue (android/java) + the existing
# ./libbtether.so packaged as lib/arm64-v8a/libbtether.so.
#
# This script does NOT run `blood build`; replace ./libbtether.so with a real arm64-v8a
# cdylib and re-run to package it. No AndroidX, no XML resources, no Gradle.
#
# Usage: ./build-apk.sh        (from any directory)
# Env overrides: ANDROID_HOME, BUILD_TOOLS_VERSION (36.0.0), PLATFORM (android-36)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
BUILD_TOOLS_VERSION="${BUILD_TOOLS_VERSION:-36.0.0}"
PLATFORM="${PLATFORM:-android-36}"
BT="$ANDROID_HOME/build-tools/$BUILD_TOOLS_VERSION"
ANDROID_JAR="$ANDROID_HOME/platforms/$PLATFORM/android.jar"

SRC_DIR="$ROOT/android/java"
MANIFEST="$ROOT/android/AndroidManifest.xml"
LIB="$ROOT/libbtether.so"
KEYSTORE="$ROOT/android/debug.keystore"
BUILD="$ROOT/build"
OUT="$BUILD/btether-debug.apk"

[ -x "$BT/aapt2" ] || { echo "error: aapt2 not found in $BT" >&2; exit 1; }
[ -f "$ANDROID_JAR" ] || { echo "error: android.jar not found at $ANDROID_JAR" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "error: manifest not found at $MANIFEST" >&2; exit 1; }
[ -f "$LIB" ] || { echo "error: $LIB not found (expected existing arm64-v8a cdylib; this script does not run blood build)" >&2; exit 1; }

rm -rf "$BUILD"
mkdir -p "$BUILD/classes" "$BUILD/dex" "$BUILD/gen" "$BUILD/stage/lib/arm64-v8a"

echo "== 1. aapt2 compile + link (generates R.java for resource references in Java)"
RES_DIR="$ROOT/android/res"
RES_ARGS=()
if [ -d "$RES_DIR" ]; then
  "$BT/aapt2" compile --dir "$RES_DIR" -o "$BUILD/res.zip"
  RES_ARGS+=("$BUILD/res.zip")
fi
"$BT/aapt2" link -o "$BUILD/unsigned.apk" -I "$ANDROID_JAR" \
  --manifest "$MANIFEST" \
  --min-sdk-version 28 --target-sdk-version 36 \
  --version-code 1 --version-name 0.1.0-v0 --java "$BUILD/gen" "${RES_ARGS[@]}"

echo "== 2. javac (--release 8, android.jar, incl. generated R.java)"
JAVA_SOURCES=$(find "$SRC_DIR" -name '*.java' -print | sort; find "$BUILD/gen" -name '*.java' -print | sort)
[ -n "$JAVA_SOURCES" ] || { echo "error: no Java sources under $SRC_DIR" >&2; exit 1; }
# shellcheck disable=SC2086
javac --release 8 -Xlint:-options -cp "$ANDROID_JAR" -d "$BUILD/classes" $JAVA_SOURCES

echo "== 3. d8 (min-api 28)"
CLASS_FILES=()
while IFS= read -r f; do CLASS_FILES+=("$f"); done < <(find "$BUILD/classes" -name '*.class' -print | sort)
"$BT/d8" --release --min-api 28 --lib "$ANDROID_JAR" --output "$BUILD/dex" "${CLASS_FILES[@]}"
ls -la "$BUILD/dex"

echo "== 4. package classes.dex + lib/arm64-v8a/libbtether.so"
cp "$BUILD/unsigned.apk" "$BUILD/stage/base.apk"
cp "$BUILD/dex/classes.dex" "$BUILD/stage/classes.dex"
cp "$LIB" "$BUILD/stage/lib/arm64-v8a/libbtether.so"
(cd "$BUILD/stage" && zip -q -u base.apk classes.dex lib/arm64-v8a/libbtether.so)

echo "== 5. zipalign (-P 16 -f 4; -P replaces -p on build-tools 36)"
"$BT/zipalign" -P 16 -f 4 "$BUILD/stage/base.apk" "$BUILD/aligned.apk"

echo "== 6. debug keystore + apksigner"
if [ ! -f "$KEYSTORE" ]; then
  keytool -genkeypair -keystore "$KEYSTORE" -storetype PKCS12 \
    -storepass android -keypass android -alias androiddebugkey \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=Android Debug,O=Android,C=US"
fi
# Default output of build-tools 36 apksigner with minSdk 28 is a v3 signature
# (verified below); v4 idsig output is disabled to keep build/ to a single APK.
"$BT/apksigner" sign --ks "$KEYSTORE" --ks-pass pass:android \
  --key-pass pass:android --ks-key-alias androiddebugkey \
  --v4-signing-enabled false \
  --out "$OUT" "$BUILD/aligned.apk"

echo "== 7. verify"
"$BT/apksigner" verify --verbose --print-certs "$OUT"
echo "-- aapt2 dump badging"
"$BT/aapt2" dump badging "$OUT"
echo "-- key APK entries"
unzip -l "$OUT" | grep -E 'classes\.dex|lib/arm64-v8a/libbtether\.so|AndroidManifest\.xml|resources\.arsc' || true
cp "$OUT" "$ROOT/btether-debug.apk"
echo "APK: $OUT"
echo "APK: $ROOT/btether-debug.apk"
