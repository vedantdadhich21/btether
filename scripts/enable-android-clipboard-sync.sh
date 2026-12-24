#!/bin/sh
# Enable true automatic phone -> Mac clipboard sync on Android 10+ with KDE Connect.
# Requires USB debugging authorized once (or wireless adb already connected).
set -eu
ADB="${ADB:-$(command -v adb || echo /opt/homebrew/bin/adb)}"
"$ADB" devices
"$ADB" -d shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS
"$ADB" -d shell appops set org.kde.kdeconnect_tp SYSTEM_ALERT_WINDOW allow
"$ADB" -d shell am force-stop org.kde.kdeconnect_tp
echo "Done. Reopen KDE Connect on the phone once; copying on Android will now sync automatically."
