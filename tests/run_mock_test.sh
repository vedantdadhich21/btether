#!/bin/sh
# Full mock-phone integration test. Needs TCP 1716/17416 free (quit btether.app first).
set -eu
cd "$(dirname "$0")/.."
ORIG_HOME="$HOME"
if [ ! -f tests/mock_cert.pem ]; then
  openssl ecparam -name prime256v1 -genkey -noout -out tests/mock_key.pem >/dev/null 2>&1
  openssl req -new -x509 -key tests/mock_key.pem -out tests/mock_cert.pem -days 365 \
    -subj "/CN=mockphone1234567890abcdef/O=KDE/OU=KDE Connect" >/dev/null 2>&1
fi
MOCK_ID="mockphone1234567890abcdef"
FP=$(openssl x509 -in tests/mock_cert.pem -outform DER | shasum -a 256 | awk '{print $1}' | python3 -c 'import sys; h=sys.stdin.read().strip(); print(":".join(h[i:i+2] for i in range(0,len(h),2)))')
TMP=$(mktemp -d /tmp/btether-mock.XXXXXX)
mkdir -p "$TMP/Library/Application Support/Tether" "$TMP/.config/btether" "$TMP/Downloads" "$TMP/.cache/btether"
pbpaste > "$TMP/clipboard.bak" 2>/dev/null || true
cp "$ORIG_HOME/Library/Application Support/Tether/identity.p12" "$TMP/Library/Application Support/Tether/"
cp "$ORIG_HOME/Library/Application Support/Tether/identity.pass" "$TMP/Library/Application Support/Tether/"
cp "$ORIG_HOME/Library/Application Support/Tether/certificate.pem" "$TMP/Library/Application Support/Tether/"
DEVICE_ID=$(sed -n 's/^device_id=//p' "$ORIG_HOME/.config/btether/config" 2>/dev/null | head -1)
[ -n "$DEVICE_ID" ] || DEVICE_ID="mockmac1234567890abcdef"
cat > "$TMP/.config/btether/config" <<EOF
device_id=$DEVICE_ID
device_name=Mac Mock
peer_id=$MOCK_ID
peer_fp=$FP
peer_ip=127.0.0.1
EOF
printf 'cmd_test_echo|Echo Test|echo hello-from-run\n' > "$TMP/.config/btether/commands"
HOME="$TMP" ./btether > "$TMP/daemon.log" 2>&1 &
DPID=$!
# wait for control socket
i=0
while [ $i -lt 30 ]; do
  if HOME="$TMP" ./btether status >/dev/null 2>&1; then break; fi
  sleep 0.2
  i=$((i+1))
done
set +e
BT_MOCK_HOME="$TMP" MOCK_ID="$MOCK_ID" python3 tests/mock_full.py
RC=$?
set -e
HOME="$TMP" ./btether stop >/dev/null 2>&1 || true
sleep 0.5
kill "$DPID" 2>/dev/null || true
wait "$DPID" 2>/dev/null || true
if [ -s "$TMP/clipboard.bak" ]; then pbcopy < "$TMP/clipboard.bak"; else pbcopy < /dev/null; fi
if [ $RC -ne 0 ]; then
  echo "=== daemon log ==="
  cat "$TMP/daemon.log"
  echo "temp home kept at $TMP"
else
  rm -rf "$TMP"
fi
exit $RC
