# btether

**KDE Connect client for macOS: Blood protocol daemon + native SwiftUI app.**

`btether` speaks KDE Connect v8 to an Android phone. It reads Tether's existing paired identity (`~/Library/Application Support/Tether/identity.p12`) so the phone does not need re-pairing. The protocol core is Blood; a small C/Objective-C bridge handles SecureTransport TLS, CoreAudio, CoreGraphics input, NSPasteboard, MediaRemote, and payload transfers. The UI is a native SwiftUI menu-bar popover plus a sidebar main window.

| | Tether (SwiftUI) | btether |
|---|---:|---:|
| Physical footprint | 23 MB background published; 50–80 MB window open | **single idle process ~15 MB** (Blood daemon + native AppKit menu bar); full SwiftUI window helper ~48 MB only while opened (`footprint`) |
| Binary | ~2.3 MB | ~0.6 MB daemon + ~2.5 MB UI |

## App UI

The app has a proper branded icon (`app/AppIcon.icns`) and a lightweight single-process design:

- **One persistent idle process**: Blood daemon + native AppKit status item in `btether.app/Contents/MacOS/btether` (~15 MB footprint, one Activity Monitor row; no Dock icon, no window). Clicking the status item briefly launches a lightweight `btether --popover` child that renders the custom-drawn popover and exits on close, so AppKit's rendering caches (~29 MB transient) never accumulate in the daemon: main stays ~15 MB even after opening/closing the popover. The SwiftUI main window lives in an on-demand helper bundle (`BtetherWindow.app`) launched only when you choose Open btether / Open Settings; closing that window quits only the helper, never the daemon/menu bar.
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
- **Android 10+ restriction (not a btether/Tether bug):** Android blocks background apps from reading the clipboard, so automatic **phone → Mac** copying is not possible in stock KDE Connect Android. Copy on the phone and tap **Send Clipboard** in KDE Connect's persistent notification (or Android 14+ Quick Settings tile); the Mac receives it immediately.
- **True automatic phone → Mac sync:** use the one-time KDE Connect READ_LOGS + overlay workaround. `scripts/enable-android-clipboard-sync.sh` or the **Run ADB Auto-Sync Setup** button in Settings → Phone Notes runs:
  `adb -d shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS`,
  `adb -d shell appops set org.kde.kdeconnect_tp SYSTEM_ALERT_WINDOW allow`,
  `adb -d shell am force-stop org.kde.kdeconnect_tp`.
  Requires USB debugging or wireless adb paired/connected once (`adb pair <ip:pairPort> <code>`, then `adb connect <ip:debugPort>`; `adb devices` must show the phone before running the setup button/script). After that Android KDE Connect reads copied text automatically and syncs it to the Mac.
- Mac→phone action from UI bumps the pasteboard so the daemon auto-sync bridge sends the full text without control-buffer truncation.

### Notifications
- Incoming notifications cached (`notifs.tsv`), cancels remove entries, silent sync stored without banners.
- **OTP auto-copy** (Tether's OneTimeCode rules): when a non-silent phone notification contains a verification code (keyword required, 4–8 digits, skips amounts/years/phone numbers, supports `G-123456`, `123 456`, `123-456`), btether copies the digits to the Mac clipboard automatically without echoing to the phone; notifications also store the code and the Notifications list shows a **Copy Code** button. Mock-verified (`Your verification code is 482913` → clipboard `482913`).
- **Native notifications owned by btether.app** (app icon and name) using `UNUserNotificationCenter` — no Script Editor/osascript attribution. The daemon queues alerts in `alerts.tsv`; the menu-bar UI drains the queue and spawns a short-lived `btether --notify` child (same app bundle identity) that posts the banner via UserNotifications and exits, so Notification framework memory never stays resident in the 15 MB daemon process. Verified delivery log: `notify ok: WhatsApp`, `notify ok: Messages`. Allow btether notifications once if prompted (Settings → Permissions → Open Settings). Ping, phone notifications, calls, shared text/links, and received files use this queue. Byte-count-only logs.
- **Live verified**: active notifications from Cherrygram/Snapchat received and shown in UI; lock capability parsed from peer identity (814 bytes of phone capabilities).
- Inline reply (`kdeconnect.notification.reply`) and dismiss (`kdeconnect.notification.request` cancel) from UI/CLI; mock-verified.
- Active notification request and manual Refresh.

### SMS and contacts
- Threads with dedupe, contact-name resolution, chronological history, conversation history request, send with optimistic UI, New Message sheet, SMS attachment download (sanitized filename).
- **Live verified**: 597 conversations / 610 messages, contact lookup ("Papa"), thread history bubbles, message loading.
- **Live verified**: 700 contacts synced via UID/timestamp diff → vCard fetch.

### Calls, status, lock, mute
- Battery (numeric), connectivity (network type + strongest signal), lock state, telephony notifications (with cancel handling).
- **Mute Ringer** is shown only while `callState == ringing` (incoming call card in the menu-bar popover and Overview/helper window), matching Android KDE Connect's telephony plugin: it unmutes on ringing and mute only takes effect while the call is actively ringing. Clicking mute outside a call previously did nothing by protocol design, so it is no longer offered then.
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
- Outgoing file share (`sendfile` / UI Choose Files / drag-drop): payload TLS server on 1739–1764, pinned client cert, serves exactly the advertised size, filename sanitized, temp + atomic rename for received files, verified byte-for-byte. Transfers run in a detached thread with a 1 MB socket buffer and single TLS flush; the control call returns immediately ("sending …"), leaving the daemon/UI responsive, and completion is logged to transfers.tsv. Measured live: 2 MB in ~1.2 s; a control reply in 0.01 s.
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

`btether.app` launches as a menu-bar-only single process; Open btether launches the helper window on demand. Quit btether from the menu-bar popover stops the daemon and exits. Config: `~/.config/btether/config`; commands: `~/.config/btether/commands`. Caches: `~/.cache/btether/{state.tsv,threads.tsv,sms.tsv,notifs.tsv,contacts.tsv,contacts_index.tsv,transfers.tsv,runlog.tsv,albumart.img,attachments/}` written atomically with 0600 permissions; downloads go to `~/Downloads`.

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
- Idle footprint is ~15 MB in a single persistent process (Blood daemon + AppKit status item). A minimal empty AppKit status-item process alone measures ~10–11 MB on this macOS, so under 10 MB is not achievable with a native menu-bar app; the popover child is ~29 MB only while open, the main-window helper ~33 MB only while open.
- The daemon is single-threaded: incoming payload fetch and outgoing `sendfile` still run synchronously in the event loop, so a transfer can delay other packets/control replies until it finishes.
- If the phone is asleep/off Wi-Fi it shows “Waiting for phone”; it reconnects on UDP discovery or outbound dial when reachable.
