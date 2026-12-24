#!/bin/sh
# Pair Android wireless debugging with this Mac (adb TLS pairing) and enable
# KDE Connect true automatic phone -> Mac clipboard sync.
#
# Usage: scripts/pair-wireless-adb.sh <6-digit-code> [debugPort] [phoneIp]
# Keep "Pair device with pairing code" open on the phone while running this.
set -eu
ADB="${ADB:-/opt/homebrew/bin/adb}"
CODE="${1:-}"
[ -n "$CODE" ] || { echo "usage: $0 <pairing-code> [connect-port] [phone-ip]"; exit 2; }
CONNECT_PORT="${2:-}"
PHONE_IP="${3:-}"

find_service() {
  TYPE="$1"
  OUT=$(mktemp)
  dns-sd -B "_adb-tls-$TYPE._tcp" local > "$OUT" 2>&1 &
  PID=$!
  sleep 2.5
  kill $PID 2>/dev/null || true
  INST=$(grep "_adb-tls-$TYPE._tcp" "$OUT" | grep -v "STARTING\|Browsing\|Service Type" | tail -1 | awk '{print $NF}')
  rm -f "$OUT"
  [ -n "$INST" ] || return 1
  OUT2=$(mktemp)
  dns-sd -L "$INST" "_adb-tls-$TYPE._tcp" local > "$OUT2" 2>&1 &
  PID=$!
  sleep 2
  kill $PID 2>/dev/null || true
  LINE=$(grep "can be reached at" "$OUT2" | tail -1 || true)
  rm -f "$OUT2"
  [ -n "$LINE" ] || return 1
  HOSTPORT=$(echo "$LINE" | sed -E 's/.*can be reached at ([^ ]+).*/\1/')
  HOST=${HOSTPORT%:*}
  PORT=${HOSTPORT##*:}
  HOST=${HOST%.}
}

find_service pair || { echo "No _adb-tls-pairing._tcp service found. Open 'Pair device with pairing code' on the phone and keep it open."; exit 1; }
IP="$PHONE_IP"
if [ -z "$IP" ]; then
  OUT=$(mktemp)
  dns-sd -G v4 "$HOST" > "$OUT" 2>&1 &
  PID=$!
  sleep 2
  kill $PID 2>/dev/null || true
  IP=$(grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' "$OUT" | head -1)
  rm -f "$OUT"
fi
[ -n "$IP" ] || { echo "Could not resolve phone IP from $HOST"; exit 1; }
echo "Pairing with $IP:$PORT ..."
"$ADB" pair "$IP:$PORT" "$CODE" || { echo "Pairing failed - reopen 'Pair device with pairing code' for a fresh code and try again immediately."; exit 1; }

if [ -z "$CONNECT_PORT" ]; then
  for i in 1 2 3 4 5; do
    if find_service connect; then CONNECT_PORT="$PORT"; break; fi
    sleep 2
  done
fi
if [ -n "$CONNECT_PORT" ]; then
  "$ADB" connect "$IP:$CONNECT_PORT" || true
fi
echo "=== adb devices ==="
"$ADB" devices -l
echo "=== enabling KDE Connect clipboard auto-sync ==="
"$ADB" -d shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS
"$ADB" -d shell appops set org.kde.kdeconnect_tp SYSTEM_ALERT_WINDOW allow
"$ADB" -d shell am force-stop org.kde.kdeconnect_tp
echo "Done. Reopen KDE Connect on the phone once if it was closed."
