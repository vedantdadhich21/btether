# btether

KDE Connect client for macOS. Blood protocol daemon + native AppKit menu bar + on-demand SwiftUI window.

Reuses your existing Tether pairing (`~/Library/Application Support/Tether/identity.p12`), so the phone does not need to be paired again.

## Features

- **Connection:** UDP discovery on 1716, outbound dial fallback, TLS with pinned peer certificate and post-TLS device-ID check.
- **Clipboard:** Mac → phone automatic. Phone → Mac automatic on Android 10+ only with the one-time READ_LOGS workaround (see below); otherwise use KDE Connect's Send Clipboard action.
- **Notifications:** native macOS banners; inline reply/dismiss; OTP detection copies codes straight to the Mac clipboard.
- **SMS:** threads, contacts, history, composer, attachments.
- **Files:** send/receive over pinned TLS payload side channel (1739–1764), async sends, downloads to `~/Downloads`.
- **Media:** play/pause/next/prev, volume, seek, album art, progress; phone can also control this Mac as a player/volume sink.
- **Phone controls:** find phone, ring Mac, mute ringer during incoming call, lock (only if the peer advertises it), SFTP credential request.
- **Commands:** editable remote command list shared with the phone, run log.
- **Contacts:** vCard sync with change tracking.
- **Remote input:** phone touchpad/keyboard via CoreGraphics (needs Accessibility permission).

## Memory

| State | Footprint |
|---|---:|
| Menu-bar idle (daemon + status item) | ~12–15 MB |
| Popover open (helper process) | ~25 MB while open, exits on close |
| Main window open (SwiftUI helper) | ~48 MB while open, exits on close |

An empty AppKit status-item app is ~10–11 MB on macOS, so under 10 MB is not achievable with a native menu bar.

## Build

```sh
blood check
blood test
sh scripts/build-app.sh
open btether.app
```

Requires Blood and macOS 13+ with Xcode Command Line Tools.

## Requirements on the phone

- KDE Connect Android paired with Tether.
- Same Wi-Fi network as the Mac.

## True automatic phone → Mac clipboard (optional, one-time)

Android 10+ blocks background clipboard reads. KDE Connect's supported workaround needs two grants:

```sh
adb -d shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS
adb -d shell appops set org.kde.kdeconnect_tp SYSTEM_ALERT_WINDOW allow
adb -d shell am force-stop org.kde.kdeconnect_tp
```

Works over USB debugging or wireless adb. Also available in **Settings → Phone Notes → Run ADB Auto-Sync Setup** and `scripts/enable-android-clipboard-sync.sh`. No adb is needed after the one-time grant.

## Config and data

- Config: `~/.config/btether/config`
- Commands: `~/.config/btether/commands` (`id|name|command`)
- Caches/state: `~/.cache/btether/`
- Downloads: `~/Downloads`

## CLI

```sh
./btether status
./btether ping "text"
./btether ring
./btether media play|pause|toggle|next|prev
./btether sendfile /path/file
./btether sms <number> <text>
./btether threads
./btether history <thread_id>
./btether contacts
./btether notifs
./btether notifreply <id> <text>
./btether notifdismiss <id>
./btether stop
```

## Tests

- `blood test` — 11 unit tests.
- `sh tests/run_mock_test.sh` — 44-check mock-phone suite (protocol, media player validation, files, SMS, contacts, notifications, OTP copy, commands). Quit `btether.app` first; ports 1716/17416 must be free.

## Not implemented yet

- Finder drive (SFTP/SSH + ADB + NFS mount)
- Pairing/re-pair UI and unpair
- mDNS/Bonjour, Tailscale, multi-device
- Presenter laser overlay and floating call card
- Auto-update and notarized signing

## Layout

- `main.blood` — protocol, daemon loop, CLI, control commands
- `kdc_tls.m` — TLS/sockets, payload transfers, CoreAudio/MediaRemote, pasteboard, menu bar, OTP detector
- `app/popover.m` — standalone popover renderer
- `app/ui/` — on-demand SwiftUI main window
- `tests/` — mock phone tests
- `scripts/` — app build, icon generator, clipboard sync setup

## License

GPL-2.0, matching Tether.
