#!/usr/bin/env bash
# Build release assets: btether-mac.zip (btether.app) + btether-android.apk + SHA256SUMS.
#
# Usage: scripts/make-release.sh v1.0.0
# Then publish with:
#   gh release create v1.0.0 dist/v1.0.0/btether-mac.zip dist/v1.0.0/btether-android.apk dist/v1.0.0/SHA256SUMS --title "btether v1.0.0" --notes-file notes.md
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${1:?usage: make-release.sh <version-tag, e.g. v1.0.0>}"
export PATH="$HOME/.blood/bin:$PATH"
command -v blood >/dev/null || { echo "error: blood not found (expected ~/.blood/bin/blood)" >&2; exit 1; }

blood check .
blood test .
sh scripts/build-app.sh
(cd android && ./build-core.sh && ./build-apk.sh)

DIST="dist/$VERSION"
rm -rf "$DIST"
mkdir -p "$DIST"
ditto -c -k --keepParent btether.app "$DIST/btether-mac.zip"
cp android/btether-debug.apk "$DIST/btether-android.apk"
(cd "$DIST" && shasum -a 256 btether-mac.zip btether-android.apk > SHA256SUMS)
ls -lh "$DIST"
echo "Created $DIST. Publish with:"
echo "  gh release create $VERSION $DIST/btether-mac.zip $DIST/btether-android.apk $DIST/SHA256SUMS --title \"btether $VERSION\" --notes-file <notes.md>"
