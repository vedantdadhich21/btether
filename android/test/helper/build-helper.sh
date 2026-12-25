#!/usr/bin/env bash
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"; BT="$SDK/build-tools/36.0.0"; AJ="$SDK/platforms/android-36/android.jar"
OUT="$D/build"; rm -rf "$OUT"; mkdir -p "$OUT/classes" "$OUT/dex"
javac --release 8 -Xlint:-options -cp "$AJ" -d "$OUT/classes" $(find "$D/java" -name '*.java')
"$BT/d8" --release --min-api 28 --lib "$AJ" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')
"$BT/aapt2" link -o "$OUT/base.apk" -I "$AJ" --manifest "$D/AndroidManifest.xml" --min-sdk-version 28 --target-sdk-version 36 --version-code 1 --version-name 1.0
cp "$OUT/dex/classes.dex" "$OUT/classes.dex"
(cd "$OUT" && zip -q base.apk classes.dex)
"$BT/zipalign" -P 16 -f 4 "$OUT/base.apk" "$OUT/aligned.apk"
KS="$D/debug.keystore"
if [ ! -f "$KS" ]; then keytool -genkeypair -keystore "$KS" -storetype PKCS12 -storepass android -keypass android -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1; fi
"$BT/apksigner" sign --ks "$KS" --ks-pass pass:android --key-pass pass:android --ks-key-alias androiddebugkey --v4-signing-enabled false --out "$OUT/helper.apk" "$OUT/aligned.apk"
echo "helper APK: $OUT/helper.apk"
