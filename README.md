# btether

**Low-memory KDE Connect client for macOS: Blood protocol daemon + native AppKit menu-bar app.**

`btether` speaks KDE Connect v8 to an Android phone. It reads Tether's existing paired identity (`~/Library/Application Support/Tether/identity.p12`) so the phone does not need re-pairing. The protocol core is Blood; a small C/Objective-C bridge handles SecureTransport TLS, CoreAudio, CoreGraphics input, NSPasteboard, and MediaRemote.

| | Tether (SwiftUI) | btether |
|---|---:|---:|
| Physical footprint, connected | 23 MB background published; 50–80 MB window open; measured 26–38 MB RSS | **daemon 6.8–7.4 MB + menu bar 13 MB ≈ 20 MB total** (`footprint`, stable) |
| Binary | ~2.3 MB app | **~0.5 MB Blood daemon + ~220 KB menu bar** |
| Languages | Swift + SwiftUI | Blood + small C/ObjC bridge |

## What works

### Connection and discovery
- UDP discovery on 1716 (broadcast/listen) with direct presence to the paired phone; broadcasts stop while connected so Android does not drop the session.
- TCP listener on 1716–1724, plus **outbound TCP dial fallback** to the phone on 1716 with a 2-second non-blocking connect timeout (Android also listens and may wait for the desktop to dial first).
- KDE Connect v8 handshake: plaintext identity line → **TLS role inversion** (TCP dialer is TLS server, acceptor is TLS client) → newline-framed JSON packets.
- Certificate pinning (`peer_fp`) and post-TLS identity device-ID check against the pinned `peer_id`.
- Capability advertising for all implemented plugins.

### Clipboard
- Automatic **bidirectional** clipboard sync through an NSPasteboard bridge with echo suppression (`kdeconnect.clipboard`, `kdeconnect.clipboard.connect`).
- Live verified both directions with CMF by Nothing Phone 1.

### Notifications
- Incoming `kdeconnect.notification` cached in `~/.cache/btether/notifs.tsv` (id, app, title, text, reply id, time); cancels remove entries; silent sync notifications are stored without banners.
- macOS Notification Center banners via `osascript` (content is never logged; logs carry byte counts only).
- Inline reply (`kdeconnect.notification.reply`) and dismiss (`kdeconnect.notification.request` with `cancel`) via CLI and menu bar; mock-verified.
- Active notifications requested on connect (`kdeconnect.notification.request`).

### SMS and contacts
- `kdeconnect.sms.messages` cached with deduplication in `sms.tsv` and latest-per-thread summaries in `threads.tsv`; conversation history requested on demand (`smshistory <thread>`).
- SMS send with Tether's v2 request body (`version: 2`, addresses, messageBody); mock-verified (live send not exercised against a real recipient).
- SMS attachment download via payload side channel into `~/.cache/btether/attachments/` (filename sanitized); mock-verified.
- Contacts sync: request all UIDs/timestamps, diff against `contacts_index.tsv`, fetch changed vCards, parse `FN`/`TEL`, store in `contacts.tsv`. **Live verified: 700 contacts synced from the phone.**
- Live verified: 610 messages / 597 threads cached, `threads` / `history` commands working.

### Calls, status, lock
- `kdeconnect.telephony`: ringing / missed call / talking / sms notification, cancel retraction, and mute-ringer request (`kdeconnect.telephony.request_mute`); mock-verified.
- Battery with numeric parsing (`currentCharge`, `isCharging`), connectivity report (network type + strongest signal per SIM), and phone lock state (`kdeconnect.lock` / `kdeconnect.lock.request` set + state query) reflected in `status`; live battery/signal verified, lock mock-verified.
- Ring phone (`kdeconnect.findmyphone.request`) live verified; phone-triggered ring on Mac (`NSSound`) implemented.
- Phone lock command (`btether lock` / menu Lock Phone) and mute ringer command (`btether mute` / menu Mute Phone Ringer).

### Media and volume
- Phone media state displayed (`kdeconnect.mpris` title/artist/playing); play/pause/toggle/next/previous commands (`kdeconnect.mpris.request`); live verified play/pause earlier.
- **Mac as a player** for the phone's Multimedia control: responds to `requestPlayerList`, `requestNowPlaying`, `requestVolume`, `action`, `setVolume`; play/pause/next/previous through MediaRemote, volume/mute through CoreAudio; reports `kdeconnect.mpris` state. Mock-verified.
- **Mac volume panel** from the phone: sends `kdeconnect.systemvolume` sink list on connect and on `requestSinks`; applies `volume` / `muted` for sink `default` through CoreAudio. Mock-verified.
- Phone volume sink list parsed/cached from `kdeconnect.systemvolume` (per-sink control UI/command is still missing).

### Files and sharing
- **Outgoing files** (`btether sendfile <file>` / menu Send File to Phone…): binds a payload port in 1739–1764, announces `kdeconnect.share.request` with top-level `payloadSize`/`payloadTransferInfo`, serves TLS with client-certificate pinning and 64 KB streaming chunks. **Live verified** (multiple files including relative paths resolved by the CLI).
- **Incoming files**: fetches announced payloads as a pinned TLS client, sanitizes filenames (strips directories/leading dots, caps length), saves to `~/Downloads` with collision-safe names, posts a notification. **Live verified**: a 154,457-byte PDF received from the real phone; mock-verified byte-for-byte.
- Shared text/URL notifications from phone.
- SMS attachment payloads handled on the same side channel.
- SFTP credentials request (`kdeconnect.sftp.request` startBrowsing, response cached in state); mock-verified.

### Remote commands
- Sends command list (`kdeconnect.runcommand`, JSON-string `commandList` embeds `{id:{name,command}}`) on connect and on request. Defaults match Tether's three commands (Say Hello, Sleep Display, Toggle Mute); editable in `~/.config/btether/commands` as `id|name|command`.
- Executes a requested key and streams `commandStarted`, `commandOutput` (stdout lines), `commandFinished` (success/exitCode) on `kdeconnect.runcommand.output`. Mock-verified with a test command.

### Remote input
- `kdeconnect.mousepad.request`: CoreGraphics bridge implementing Tether's special-key map, clicks/double-click/middle/right, hold/release drag, scroll, Unicode typing, modifiers, and mouse move; sends `kdeconnect.mousepad.echo` ack when requested. Requires Accessibility permission (logs when dropped). Mock ack verified; event injection needs Accessibility granted to the app/daemon.
- `kdeconnect.presenter` packets are received and stored; the laser-pointer overlay window is not implemented.

### Menu bar app (`btether.app`)
- Native AppKit status item supervising the bundled Blood daemon over `127.0.0.1:17416`.
- Status line plus a detail line (battery, signal, media, lock, call), updating only on change (avoids AppKit memory growth).
- Menu: Ping Phone…, Ring Phone, Lock Phone, Mute Phone Ringer, Play/Pause Phone Media, Send File to Phone…, Send SMS…, Reply to Latest Notification…, Dismiss Latest Notification, Send Clipboard to Phone, Open Downloads Folder, Restart btether, Quit btether.

### CLI
```sh
./btether status                 # connection + battery/signal/media/lock/call
./btether ping "hello"
./btether clip "text"
./btether ring
./btether media play|pause|toggle|next|prev
./btether lock
./btether mute
./btether sendfile /path/file     # relative paths resolved
./btether sms <number> <text>
./btether threads                # latest message per SMS thread
./btether history <thread_id>    # cached messages for a thread
./btether smshistory <thread_id> # ask phone for conversation history
./btether smslist                # all cached SMS lines (TSV)
./btether contacts               # synced contacts (name, number)
./btether notifs                 # active phone notifications
./btether notifreply <id> <text>
./btether notifdismiss <id>
./btether latestnotif
./btether sftp                   # ask phone to start its SFTP server / cache credentials
./btether sftpinfo
./btether info                    # same as status
./btether stop
```

## Not yet at one-to-one Tether parity

These Tether features are **not implemented** (do not assume otherwise):
- Full SwiftUI-style main window/tabs and browse/read UI (messages threads list with contact names, notifications list with actions, files/transfers view, commands editor, settings). btether currently exposes menu-bar actions and CLI/cache files.
- Pairing / re-pair UI, trust prompts, unpair; btether reuses the existing Tether pairing and only logs `kdeconnect.pair` packets.
- mDNS/Bonjour advertising and browsing, raw mDNS watching, Tailscale discovery, manual IP configuration UI, and multi-device support (single paired device in `~/.config/btether/config`).
- Native notification actions directly on the macOS banner, notification artwork/image payloads, OTP code detection/auto-copy, WhatsApp/Messages native-duplicate filtering.
- Floating caller card and call media pausing (mute ringer and notifications work).
- Presenter laser-pointer overlay window.
- Mac-as-player rich metadata (current title/artist/album/artwork/seek); btether reports “Media on this Mac” with accurate play state and volume.
- Phone volume control UI/CLI and per-sink incremental updates beyond parsing the sink list.
- **Finder drive**: SFTP/SSH + ADB file transports, the local NFSv3 server, and mounting the phone as a Finder drive. Only SFTP credential request/caching exists.
- Auto-update, Developer ID signing/notarization, launch-at-login, and Tether's 54-test suite parity.

## Build and run

```sh
blood check
blood test                       # 8/8 unit tests
sh scripts/build-app.sh          # builds btether.app with bundled Blood daemon + menu bar
open btether.app
```

Run the daemon directly (quit Tether and btether.app first, both bind 1716):
```sh
./btether
```

Config: `~/.config/btether/config` (`device_id`, `device_name`, `peer_id`, `peer_fp`, `peer_ip`); commands: `~/.config/btether/commands`.
Caches/state: `~/.cache/btether/{state.tsv,threads.tsv,sms.tsv,notifs.tsv,contacts.tsv,contacts_index.tsv,attachments/}`; received files go to `~/Downloads`.

## Tests

- `blood test` — 8 unit tests (config parser, JSON escaping, fingerprint compare, packet builders, string booleans, JSON quoting, vCard parsing, filename sanitization).
- `sh tests/run_mock_test.sh` — full mock-phone integration test (35 checks): identity/capabilities, every initial plugin request, Mac sink list, run-command config, SMS cache/dedupe/send, contacts request/save, notifications sync/cancel/reply/dismiss, telephony, connectivity, battery, lock, remote volume, media commands, Mac-as-player, Mac volume request, mousepad ack, incoming file payload (including `../` traversal sanitization), SMS attachment payload, outgoing file payload over pinned TLS, and programmatic `kdeconnect.sftp.request`. Requires ports 1716/17416 free, so quit `btether.app` first. Latest result: **MOCK FULL: PASS**.
- Live phone verification in this session: stable single TLS connection (CMF by Nothing Phone 1, `192.168.1.38`), battery/signal state, automatic clipboard both ways, notifications (including cancellations), 700 contacts synced, SMS threads/messages cached, history fetch, ping, ring, media commands, outgoing file share, incoming 154,457-byte PDF saved to Downloads.

## Architecture

- `main.blood` — protocol state, JSON packet builders/parsers, plugin handlers, daemon loop (select/poll over listener, UDP, control socket), caches, CLI.
- `kdc_tls.m` — C/Objective-C bridge: SecureTransport TLS with mutual cert auth + SHA-256 pinning, sockets, payload TLS side-channel streaming, NSPasteboard, notifications, CoreAudio volume, MediaRemote commands, CoreGraphics input synthesis, shell command capture, file I/O, control socket.
- `app/menubar.m` — AppKit status item and actions.
- `tests/mock_full.py`, `tests/run_mock_test.sh` — full protocol test against a Python mock phone.

## Honest notes

- Tether is GPL-2.0; this project follows the same license and reads the user's existing Tether pairing files.
- Single-threaded daemon: payload receive fetches block the main loop for the duration of a transfer; large transfers pause other packet handling until complete.
- Sensitive content (clipboard, notification text, SMS bodies, file contents) is not written to the daemon log; caches are local user-only files (0600 where written by the bridge).
- `btether-menubar` must be granted Accessibility permission for phone touchpad/keyboard input to synthesize events; otherwise input packets are dropped with a log line (ack is still sent).
- Keep Tether's main app closed while btether owns port 1716 (`btether stop` / Quit btether frees it).
