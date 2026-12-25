# btether

KDE Connect-compatible client for macOS. Blood protocol daemon + native AppKit menu bar + on-demand SwiftUI window.

Includes its own Android companion app in [`android/`](android/README.md) (Blood protocol core + thin Java glue), so the phone no longer needs KDE Connect Android. The Mac app still reuses your existing Tether pairing identity (`~/Library/Application Support/Tether/identity.p12`) if you have one; otherwise it generates its own on first launch. Switching the phone to the bundled app is automatic pairing, not a re-pair of the Mac.

## Install (no coding needed)

**Mac:** download `btether-mac.zip` from [Releases](https://github.com/vedantdadhich21/btether/releases), unzip, move `btether.app` to Applications, then **right-click the app → Open** once (it is unsigned, so macOS warns the first time — that is expected). A menu-bar icon appears and btether creates its own identity on first launch; nothing else needs to be installed.

**Android:** download `btether-android.apk` from the same release, allow installs from your browser/Files, install, open btether and follow the Setup screen top to bottom: **Start btether service**, **Grant notification access**, **Allow notifications**, **Ignore battery optimization**. If Android refuses the notification-access switch (common for sideloaded apps on Android 13+), the Setup screen shows the fix: App info → ⋮ → Allow restricted settings, then enable it again.

**Pairing:** on the Mac choose **Pair New Phone** (Settings, or run `btether pair`); on the phone tap **Start btether service**. They find each other on the same Wi-Fi automatically — no IP addresses to type, ever (address changes are learned and remembered). For use across networks, add Tailscale on both devices and set `peer_alt=` (see Config).

## Features

- **Connection:** UDP discovery on 1716, outbound dial fallback, TLS with pinned peer certificate and post-TLS device-ID check.
- **Clipboard:** Mac → phone automatic. Phone → Mac automatic while the btether Android app is focused, one tap on **Send clipboard** in its notification, or fully automatic in the background with the optional btether keyboard selected (keeping Gboard keeps the focused/one-tap paths; Android blocks background reads by ordinary apps). The legacy KDE Connect READ_LOGS workaround remains below.
- **Notifications:** native macOS banners; inline reply/dismiss; OTP detection copies codes straight to the Mac clipboard. Clicking a notification in the main window expands it to reveal Copy Code (for OTPs), Reply, Dismiss and Copy Text, and clicking a banner opens the Notifications pane with the newest code expanded. The bundled Android app mirrors notifications, inline replies and dismissals; Android 15+ hides OTP/2FA text from non-trusted listeners.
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

## Android companion app

Install [`android/btether-debug.apk`](android/btether-debug.apk) (arm64-v8a, Android 9+, debug-signed) on the phone, or build it with `cd android && ./build-core.sh && ./build-apk.sh`.

1. Open **btether**; allow notifications, grant notification access, allow unrestricted battery, then **Start btether service**.
2. Tap **Copy Mac config** and merge its `peer_id`, `peer_fp`, `peer_ip` lines into `~/.config/btether/config` on the Mac (literal `key=value`, no quotes). Restart `btether.app`. Or run `btether pair` on the Mac (or Settings → **Pair New Phone**) and tap **Start btether service** on the phone — the Mac adopts the first connecting device and persists its identity/IP itself. After pairing, no fixed IP is needed: the Mac learns the phone’s current address via UDP discovery and writes it back to the config whenever DHCP changes it.
3. Same Wi-Fi as the Mac; disable/uninstall KDE Connect Android so it does not hold port 1716.

The bundled app covers notifications (mirror/reply/dismiss), clipboard both ways (plus a Quick Settings tile and home-screen widget button for one-tap sending), play/pause/next/previous media control with album art, file sharing both ways (Android share sheet → Mac `~/Downloads`; Mac `sendfile` → phone `received/`), battery, find-phone, ping and UDP discovery. The Mac daemon only sends requests the connected phone advertises support for, so with btether-android the SMS/SFTP/lock/mute commands answer “phone app does not support …” instead of silently doing nothing (they still work with legacy KDE Connect peers). The phone pins the first Mac certificate it completes TLS with; clear the pin in the app to pair a different Mac. Details, limitations and verification are in [`android/README.md`](android/README.md).

## Legacy KDE Connect Android

The Mac daemon still speaks to KDE Connect Android using the existing Tether identity. For automatic phone → Mac clipboard with KDE Connect, Android 10+ needs its supported log/overlay workaround:

```sh
adb -d shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS
adb -d shell appops set org.kde.kdeconnect_tp SYSTEM_ALERT_WINDOW allow
adb -d shell am force-stop org.kde.kdeconnect_tp
```

Works over USB debugging or wireless adb via `scripts/enable-android-clipboard-sync.sh`; no adb is needed after the one-time grant. On Android 16 with KDE Connect 1.37.6 this workaround currently does not capture clipboard changes, which is why the bundled Android app uses focused reads plus the one-tap notification action instead.

## Config and data

- Config: `~/.config/btether/config`
- Remote fallback: optional `peer_alt=` in the config — a hostname (e.g. Tailscale magic-DNS) or tailnet IP dialed when the LAN address is unreachable, so the phone stays reachable across networks with no fixed IP assumed.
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
./btether pair
```

## Tests

- `blood test` — 11 unit tests.
- `sh tests/run_mock_test.sh` — 44-check mock-phone suite (protocol, media player validation, files, SMS, contacts, notifications, OTP copy, commands). Quit `btether.app` first; ports 1716/17416 must be free.
- Android app: `cd android && ./build-core.sh` (13 Blood core tests) and `python3 test/emulator_e2e.py` (42 checks on an Android 16 arm64 emulator/device) plus `python3 test/pin_test.py` (5 checks). See [`android/README.md`](android/README.md).

## Not implemented yet

- Finder drive (SFTP/SSH + ADB + NFS mount)
- Pairing/re-pair UI and unpair (Mac + Android pairing screens)
- mDNS/Bonjour, Tailscale, multi-device
- Presenter laser overlay and floating call card
- Auto-update and notarized signing

## Layout

- `android/` — Android companion app (Blood core + Java glue + APK + E2E tests)
- `main.blood` — protocol, daemon loop, CLI, control commands
- `kdc_tls.m` — TLS/sockets, payload transfers, CoreAudio/MediaRemote, pasteboard, menu bar, OTP detector
- `app/popover.m` — standalone popover renderer
- `app/ui/` — on-demand SwiftUI main window
- `tests/` — mock phone tests
- `scripts/` — app build, icon generator, clipboard sync setup

## License

GPL-2.0, matching Tether.
