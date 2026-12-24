#!/bin/sh
# Build the Blood daemon + native SwiftUI menu-bar/window app into btether.app
set -eu
cd "$(dirname "$0")/.."
APP=btether.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
blood build --release -o "$APP/Contents/Resources/btether"
swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macos13.0 \
  -framework SwiftUI -framework AppKit -framework UniformTypeIdentifiers -framework UserNotifications \
  app/ui/*.swift -o "$APP/Contents/MacOS/btether-menubar"
cp app/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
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
  <key>CFBundleShortVersionString</key><string>0.3.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "built $APP"
