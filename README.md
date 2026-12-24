# btether

**Headless KDE Connect core for macOS, written in Blood.**

`btether` is a small native daemon that speaks the KDE Connect protocol to an Android phone, replacing Tether's SwiftUI runtime overhead with a ~272 KB Blood binary. It reads Tether's existing pairing identity, so the phone does not need to be paired again.

| | Tether (SwiftUI) | btether (Blood) |
|---|---:|---:|
| Resident memory | 23 MB connected in background (Tether's published number); 50–80 MB with window open / long conversations; measured 26–38 MB RSS in this session | **6.0–7.8 MB idle, 9.5 MB connected** (mock peer) |
| Binary | ~2.3 MB app | **272 KB** |
| Languages | Swift + SwiftUI | Blood + small C TLS bridge |

## What works

- UDP discovery broadcast/listen on 1716 with the existing device ID/name, plus direct presence to the paired phone.
- TCP listener 1716–1724 and the KDE Connect v8 handshake: plaintext identity line → **TLS role inversion** (TCP initiator is TLS server, acceptor is TLS client) → encrypted JSON-line packets.
- Certificate pinning: the peer's SHA-256 certificate fingerprint must match `peer_fp` in config; device ID must match `peer_id`.
- Phone → Mac: ping, automatic clipboard sync (NSPasteboard bridge, echo-suppressed), phone notifications (log + macOS Notification Center), share text, numeric battery/charging, telephony logging, ring Mac.
- Mac → phone: automatic clipboard sync, `btether ping "text"`, `btether ring` (Find Phone), `btether media play|pause|toggle|next|prev`, menu bar equivalents.
- Live verified with CMF by Nothing Phone 1: stable TLS connection, battery `31% charging=false`, clipboard both directions (phone→Mac 3366 bytes, Mac→phone 38 bytes), notifications arriving, ping/ring/media commands accepted.
- Local control socket on `127.0.0.1:17416`: `status`, `ping`, `clip`, `stop`.

Not ported yet (Tether parity): full SwiftUI-style main window/tabs, pairing UI, SMS/contacts browsing and reply, file transfers and Finder/SFTP/NFS drive, album art/MediaRemote Mac-as-player, phone volume panel, mousepad/keyboard/presenter, Tailscale/mDNS/Bonjour discovery, run-commands, notification reply/dismiss/actions. This is not yet a full feature clone.

## Menu bar app

A native status-bar wrapper (`btether.app`) supervises the Blood daemon and talks to it over `127.0.0.1:17416`.

```sh
sh scripts/build-app.sh
open btether.app
```

Menu: status line (`Connected — <ip>` / `Disconnected — waiting for phone`), **Ping Phone…**, **Send Clipboard to Phone**, **Restart btether**, **Quit btether**. The icon switches between `iphone.gen3` and `iphone.slash`; the app auto-starts the bundled Blood daemon if it is not already running.

Footprint note: the daemon is **2.4 MB** (`footprint`); the AppKit status-item process is **12–13 MB** physical footprint (RSS looks larger because every AppKit process maps shared system frameworks). Total ≈ **15 MB** — about 1.5× below Tether's best published 23 MB connected-background figure and 3–5× below its 50–80 MB window-open figure. AppKit's status bar is the floor for a native menu-bar item; the headless daemon alone stays under 3 MB footprint.

## Build and run

```sh
blood build --release -o btether
sh scripts/import-tether.sh   # reads Tether's paired identity + phone fingerprint from defaults
./btether                     # daemon; quit Tether first (same TCP port 1716)
```

The daemon loads `~/Library/Application Support/Tether/identity.p12` and `identity.pass` directly and keeps using Tether's certificate and device ID. Config lives at `~/.config/btether/config`:

```
device_id=...
device_name=...
peer_id=...
peer_fp=aa:bb:...
peer_ip=192.168.1.38
```

Control while running:

```sh
./btether status
./btether ping "hello from the Mac"
./btether clip "text sent to phone clipboard"
./btether stop
```

## Test with a mock phone

`tests/mock_phone.py` connects to `127.0.0.1:1716`, sends the plaintext identity line, becomes the TLS server (same role inversion as KDE Connect), verifies identity exchange, sends ping/clipboard/battery/notification/share packets, and expects `btether ping` back.

```sh
cd tests
openssl ecparam -name prime256v1 -genkey -noout -out mock_key.pem
openssl req -new -x509 -key mock_key.pem -out mock_cert.pem -days 365 \
  -subj "/CN=mockphone1234567890abcdef/O=KDE/OU=KDE Connect"
# write tests/mock.env with MOCK_ID + MOCK_FP (see mock_phone.py), point ~/.config/btether/config at the mock,
# run ./btether and python3 mock_phone.py, then ./btether ping "ctl ping works"
```

Verified result:

```
TLS up: TLSv1.2
from btether: [kdeconnect.identity full packet]
from btether after ctl: [{'type': 'kdeconnect.ping', 'body': {'message': 'ctl ping works'}}]
MOCK RESULT: PASS
```

## Architecture

- `main.blood` — packet JSON builders/parsers (via `std.json.Value`), protocol handlers, daemon event loop, config/control commands, 4 unit tests (`blood test`).
- `kdc_tls.c` — small C bridge using macOS SecureTransport + Security framework: PKCS#12 identity import into memory, TCP sockets, KDE Connect TLS role inversion, cert SHA-256 fingerprints, `pbcopy` clipboard sink, `osascript` notification sink, localhost control socket.
- No Qt, no Electron, no SwiftUI runtime. The TLS bridge is unavoidable because KDE Connect's self-signed cert pinning and v8 role inversion are not expressible in Blood's current `pkg/tls` client API (which validates against a trust store / SAN and has no client-certificate support).

## Honest notes

- Tether is GPL-2.0; this project follows the same license and reuses the user's existing Tether pairing files.
- The real phone was off the local Wi-Fi during final verification (`192.168.1.36/.38` unreachable), so connected behaviour was verified against a local mock KDE Connect peer; the daemon is left running with the real phone config and should reconnect when the phone returns.
- `btether` is single-threaded and handles one active phone connection at a time.
- Sensitive content is not written to logs: ping/notification/share/clipboard are logged as byte counts only. The daemon verifies the certificate fingerprint (pinned in config) and the post-TLS identity's deviceId against the pinned peer id.
