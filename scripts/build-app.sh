#!/bin/sh
# Build the Blood daemon + AppKit menu-bar wrapper into btether.app
set -eu
cd "$(dirname "$0")/.."
APP=btether.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
blood build --release -o "$APP/Contents/Resources/btether"
clang -fobjc-arc -O2 -framework Cocoa -o "$APP/Contents/MacOS/btether-menubar" app/menubar.m
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>btether-menubar</string>
  <key>CFBundleIdentifier</key><string>com.vedantdadhich.btether</string>
  <key>CFBundleName</key><string>btether</string>
  <key>CFBundleDisplayName</key><string>btether</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "built $APP"
