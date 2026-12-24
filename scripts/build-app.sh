#!/bin/sh
# Build btether.app: Blood daemon + native AppKit menu-bar UI in one process,
# plus an on-demand SwiftUI window helper launched only when the full window is opened.
set -eu
cd "$(dirname "$0")/.."
APP=btether.app
HELPER="$APP/Contents/Library/Helpers/BtetherWindow.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$HELPER/Contents/MacOS" "$HELPER/Contents/Resources"

blood build --release -o "$APP/Contents/MacOS/btether"
cp app/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macos13.0 \
  -framework SwiftUI -framework AppKit -framework UniformTypeIdentifiers -framework UserNotifications \
  app/ui/Theme.swift app/ui/DaemonModel.swift app/ui/NotificationsBridge.swift \
  app/ui/MainWindowView.swift app/ui/OverviewPane.swift app/ui/MessagesPane.swift \
  app/ui/NotificationsPane.swift app/ui/FilesPane.swift app/ui/CommandsPane.swift \
  app/ui/SettingsPane.swift app/ui/WindowApp.swift \
  -o "$HELPER/Contents/MacOS/BtetherWindow"
cp app/AppIcon.icns "$HELPER/Contents/Resources/AppIcon.icns"

clang -fobjc-arc -O2 -framework Cocoa -framework QuartzCore -framework UserNotifications \
  -o "$APP/Contents/Library/Helpers/btether-popover" app/popover.m

cat > "$HELPER/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>BtetherWindow</string>
  <key>CFBundleIdentifier</key><string>com.vedantdadhich.btether.window</string>
  <key>CFBundleName</key><string>btether</string>
  <key>CFBundleDisplayName</key><string>btether</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.4.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>btether</string>
  <key>CFBundleIdentifier</key><string>com.vedantdadhich.btether</string>
  <key>CFBundleName</key><string>btether</string>
  <key>CFBundleDisplayName</key><string>btether</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.4.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "built $APP"
