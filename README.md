# btether

**KDE Connect client for macOS: Blood protocol daemon + native SwiftUI app.**

`btether` speaks KDE Connect v8 to an Android phone. It reads Tether's existing paired identity (`~/Library/Application Support/Tether/identity.p12`) so the phone does not need re-pairing. The protocol core is Blood; a small C/Objective-C bridge handles SecureTransport TLS, CoreAudio, CoreGraphics input, NSPasteboard, MediaRemote, and payload transfers. The UI is a native SwiftUI menu-bar popover plus a sidebar main window.

| | Tether (SwiftUI) | btether |
|---|---:|---:|
| Physical footprint | 23 MB background published; 50–80 MB window open | **menu-bar idle: ~22 MB app + ~7.5 MB daemon; window open: ~52 MB app + ~7.5 MB daemon** (`footprint`) |
| Binary | ~2.3 MB | ~0.6 MB daemon + ~2.5 MB UI |

## App UI

The flat `NSMenu` was replaced with a native SwiftUI app with a proper branded app icon (`app/AppIcon.icns`):

- **Launch is menu-bar-only**: accessory activation policy, no window, no Dock icon, and only status/state/alerts are polled (~22 MB footprint instead of ~48 MB). Open the main window from the popover; closing it releases the window, switches back to accessory and clears heavy caches; the app keeps running in the menu bar.
- **Menu-bar popover** (window-style): header + connection status, glass device card with Find / Clipboard / Send Files (and Lock only when the peer supports it) circle actions, compact Now Playing card with album art and Play/Pause + Next, menu rows for Open btether / Settings / Quit. Drop files anywhere on it to send.
- **Main window** with sidebar (device card, Overview / Messages / Notifications / Files / Commands / Settings, badge counts, battery/signal/connection footer) and detail panes:
  - **Overview**: device hero with battery gauge and status pills, Now Playing card with album art, title/artist/album, Previous / Play-Pause / Next, progress, 15 s seek controls, volume slider, battery/cellular/connection stat cards, six quick actions, notifications and recent-file previews.
  - **Messages**: searchable thread list with resolved contact names and avatars, conversation bubbles with timestamps, Load Earlier, composer, New Message sheet.
  - **Notifications**: grouped by app, relative timestamps, inline Reply, Dismiss, Copy Text, Clear All.
  - **Files**: send picker, drop target, transfer history with directional icons and status, Open Downloads.
  - **Commands**: editable command list (name + command), Add / Save & Share with the phone, recent run results.
  - **Settings**: device + pinned certificate, connection info, cache counts, folder shortcuts, Accessibility settings shortcut, About.

Built with `swiftc` (`app/ui/*.swift`) into `btether.app`; no Electron/Qt/WebView.

## What works (implemented and tested)

### Connection and discovery
- UDP broadcast/listen on 1716 with direct presence to the paired phone; broadcasts stop while connected.
- TCP listener 1716–1724 and **outbound TCP dial fallback** to the phone on 1716 with a 2-second non-blocking connect and TLS handshake timeout.
- KDE Connect v8 handshake: plaintext identity → **TLS role inversion** (TCP dialer = TLS server, acceptor = TLS client) → newline-framed JSON.
- Certificate pinning (`peer_fp`) on every connection and payload transfer; post-TLS identity device-ID mismatch closes the connection.
- Capability advertising for implemented plugins.

### Clipboard
- Automatic **Mac → phone** clipboard sync, echo-suppressed; phone clearing clipboard clears the Mac clipboard.
- Plain `kdeconnect.clipboard` and timestamped `kdeconnect.clipboard.connect` handled separately: connect packets with timestamp ≤ 0 or older than our last local change are ignored so stale phone caches don't overwrite a newer Mac clipboard. Echo regression fixed (current pasteboard compared, not stale last-sent string).
- **Android 10+ restriction (not a btether/Tether bug):** Android blocks background apps from reading the clipboard, so automatic **phone → Mac** copying is not possible in stock KDE Connect Android. Copy on the phone and tap **Send Clipboard** in KDE Connect's persistent notification (or Android 14+ Quick Settings tile); the Mac receives it immediately. True auto-sync requires KDE Connect's documented `adb shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS` + overlay workaround on the phone. This is stated in Settings → Phone Notes.
- Mac→phone action from UI bumps the pasteboard so the daemon auto-sync bridge sends the full text without control-buffer truncation.

### Notifications
- Incoming notifications cached (`notifs.tsv`), cancels remove entries, silent sync stored without banners.
- **Native notifications owned by btether.app** (`UserNotifications`, app icon and name) — no more Script Editor/osascript attribution. The daemon queues alerts in `alerts.tsv`; the app polls `alerts`, posts banners/sounds, and acknowledges with `clearalerts`. Ping, phone notifications, calls, shared text/links, and received files use this queue. byte-count-only logs.
- **Live verified**: active notifications from Cherrygram/Snapchat received and shown in UI; lock capability parsed from peer identity (814 bytes of phone capabilities).
- Inline reply (`kdeconnect.notification.reply`) and dismiss (`kdeconnect.notification.request` cancel) from UI/CLI; mock-verified.
- Active notification request and manual Refresh.

### SMS and contacts
- Threads with dedupe, contact-name resolution, chronological history, conversation history request, send with optimistic UI, New Message sheet, SMS attachment download (sanitized filename).
- **Live verified**: 597 conversations / 610 messages, contact lookup ("Papa"), thread history bubbles, message loading.
- **Live verified**: 700 contacts synced via UID/timestamp diff → vCard fetch.

### Calls, status, lock
- Battery (numeric), connectivity (network type + strongest signal), lock state, mute ringer, telephony notifications (with cancel handling).
- **Lock Phone:** KDE Connect for Android has no lock plugin (no `kdeconnect.lock.request` capability, no device-admin receiver). btether parses the phone's advertised capabilities, refuses to send a useless request, hides the Lock action when unsupported, and explains it in Settings → Phone Notes. The packet format matches Tether for desktop peers that do support lock.
- Ring Phone (`kdeconnect.findmyphone.request`) live verified; ring Mac plays a system sound.

### Media and volume — fixed
- **Live play/pause bug fixed**: KDE Connect Android requires the exact active `player` name in every `kdeconnect.mpris.request` (action, setVolume, SetPosition, albumArtUrl); player-less requests are silently dropped. btether now stores the active phone player, validates/reconciles it against `playerList`, queries per-player state, and includes `player` on all requests.
- Verified live: paused Spotify track "Спокойная ночь — Kino" → `media toggle` → `media_playing` flipped to true with position advancing, then toggled back to paused; album art (`albumart.img`, 23–38 KB), title, artist, album, duration, position, volume, can-* flags captured.
- Also live-observed the phone controlling this Mac (`mac media action: PlayPause rc=0`).
- Partial/incremental MPRIS updates (isPlaying/volume/pos/can*) applied without wiping title/artist; album art requested when URL changes; `seek` sends absolute `SetPosition` with stale-position compensation; `playervol` sends `setVolume` with player.
- **Mac as player**: player list, now-playing report, MediaRemote play/pause/next/previous, CoreAudio volume/mute, Mac sink list to the phone's volume panel.
- Phone volume sinks parsed/cached (phone sink control UI not yet added).

### Files and sharing
- Outgoing file share (`sendfile` / UI Choose Files / drag-drop): payload TLS server on 1739–1764, pinned client cert, serves exactly the advertised size, filename sanitized, temp + atomic rename for received files, verified byte-for-byte.
- Incoming files: pinned TLS fetch to a temp file then atomic rename, saved to `~/Downloads`; **live verified** a 154,457-byte PDF received from the real phone, plus mock byte-for-byte; path traversal sanitized.
- SMS attachment payloads handled and recorded.
- Shared text/URL notifications (URL not auto-opened yet).
- SFTP credential request/cache only (no Finder mount).

### Remote commands
- Default Tether commands plus editable `~/.config/btether/commands` (`id|name|command`), shared with phone on connect/request/reload.
- Executes requested commands, sends `commandStarted`, `commandOutput`, `commandFinished`; drains full child output to avoid pipe deadlock; records recent runs for the UI.

### Remote input
- `kdeconnect.mousepad.request`: CoreGraphics bridge for clicks, drag, scroll, Unicode typing, modifiers, and Tether's 33-entry special-key map; echoes ack when requested. Requires Accessibility permission (Settings pane links to it).
- Presenter packets received/stored; laser overlay not rendered yet.

## Automated tests

- `blood test`: **11/11** unit tests (config with `=`, JSON escaping/quoting, fingerprint compare, packet builders, string booleans, vCard parsing, filename sanitization, MPRIS player-carrying packets, player query/volume, etc.).
- `sh tests/run_mock_test.sh`: **43/43 checks PASS** (`MOCK FULL: PASS`), including strict Android-style MPRIS player validation (toggle/play/pause/next/prev/playervol/SetPosition all assert exact `{action, player}` bodies), incremental MPRIS updates, contacts, SMS dedupe/send/attachment, notifications reply/dismiss/cancel, telephony, lock, volume, run commands, mousepad ack, incoming/outgoing file payloads over pinned TLS, SMS attachment, SFTP request. Quit `btether.app` first (ports 1716/17416 must be free).

## Build and run

```sh
blood check
blood test
sh scripts/build-app.sh   # builds Blood daemon + SwiftUI app into btether.app
open btether.app
```

The app shows the main window on launch (pass `--background` or close the window to keep only the menu bar item). It supervises the bundled daemon and stops it on quit. Config: `~/.config/btether/config`; commands: `~/.config/btether/commands`. Caches: `~/.cache/btether/{state.tsv,threads.tsv,sms.tsv,notifs.tsv,contacts.tsv,contacts_index.tsv,transfers.tsv,runlog.tsv,albumart.img,attachments/}` written atomically with 0600 permissions; downloads go to `~/Downloads`.

## Still not at one-to-one Tether parity

- Finder drive: SFTP/SSH + ADB transports, local NFSv3 server, mount/eject UI.
- Pairing / re-pair UI, trust prompts, unpair; btether reuses the existing Tether pairing.
- mDNS/Bonjour advertising/browsing, Tailscale discovery, multi-device support, Connect-by-Address UI.
- Notification artwork/image payloads, OTP code detection/auto-copy, native banner action buttons (reply/dismiss live in the app and CLI).
- Floating incoming-call card and call media pausing.
- Presenter laser-pointer overlay window.
- Rich Mac-as-player metadata/artwork (controls/volume work; report title is generic).
- Phone volume sink control UI/CLI.
- Auto-update, Developer ID signing/notarization, launch-at-login.

## Honest notes

- Tether is GPL-2.0; this project follows the same license and reads the user's existing Tether pairing files.
- The SwiftUI app is ~22 MB menu-bar idle (daemon ~7.5 MB) and ~52 MB with the main window open (daemon stays ~7.5 MB); window close releases the hosting view and heavy caches, returning to idle footprint.
- The daemon is single-threaded: incoming payload fetch and outgoing `sendfile` still run synchronously in the event loop, so a transfer can delay other packets/control replies until it finishes.
- If the phone is asleep/off Wi-Fi it shows “Waiting for phone”; it reconnects on UDP discovery or outbound dial when reachable.
