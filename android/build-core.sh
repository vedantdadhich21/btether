#!/usr/bin/env bash
# Rebuild the Blood protocol core (android/ws/apps/btether) for android-arm64 and run its
# host tests. Output: android/libbtether.so (packaged by ./build-apk.sh).
#
# Requirements: Blood (0.0.20+, $BLOOD or ~/.blood/bin/blood), Android NDK r28+ under
# $ANDROID_HOME/ndk (default ~/Library/Android/sdk). No Gradle.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BLOOD="${BLOOD:-$HOME/.blood/bin/blood}"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  if [ -d "$ANDROID_HOME/ndk" ]; then
    ANDROID_NDK_HOME="$(ls -d "$ANDROID_HOME"/ndk/* | sort -V | tail -1)"
  fi
fi

[ -x "$BLOOD" ] || { echo "error: blood not found at $BLOOD (set BLOOD=...)" >&2; exit 1; }
[ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME" ] || {
  echo "error: Android NDK not found (set ANDROID_NDK_HOME or install under $ANDROID_HOME/ndk)" >&2; exit 1;
}
export ANDROID_HOME ANDROID_NDK_HOME

cd "$ROOT/ws/apps/btether"
"$BLOOD" check .
"$BLOOD" test .
"$BLOOD" build --emit cdylib --target android-arm64 -o "$ROOT/libbtether.so"
ls -lh "$ROOT/libbtether.so"
