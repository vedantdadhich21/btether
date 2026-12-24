#!/bin/sh
# Import the existing Tether pairing identity + pinned phone fingerprint into btether config.
# Requires Tether (subhashhhhhh/Tether) to have paired the phone once.
set -eu
mkdir -p "$HOME/.config/btether"
defaults export com.subhashh.Tether - | python3 -c '
import plistlib, sys, json, os
p = plistlib.loads(sys.stdin.buffer.read())
pd = json.loads(p["tether_paired_devices"].decode())[0]
lines = [
    f"device_id={p[\"tether_device_id\"]}",
    f"device_name={p.get(\"tether_device_name\", \"Mac\")}",
    f"peer_id={pd[\"deviceId\"]}",
    f"peer_fp={pd[\"certificateFingerprint\"]}",
    f"peer_ip={p.get(\"tether_last_peer_ip\", \"\")}",
]
path = os.path.expanduser("~/.config/btether/config")
open(path, "w").write("\n".join(lines) + "\n")
print("wrote", path)
'
echo "btether reads TLS identity directly from ~/Library/Application Support/Tether/{identity.p12,identity.pass}"
