# btether for Android

Android companion app for [btether](../README.md): a Blood protocol core plus thin Java glue for
the Android framework. It implements the KDE Connect v8 wire subset btether's Mac daemon speaks,
so the Mac app works with this app instead of KDE Connect Android.

- Package: `com.vedantdadhich.btether`
- Installable debug APK: [`btether-debug.apk`](btether-debug.apk) (arm64-v8a, minSdk 28 / Android 9, targetSdk 36 / Android 16)
- Blood core: `ws/apps/btether` (built to `libbtether.so`)
- Android glue: `android/java/...` + `android/AndroidManifest.xml`

## Features

| Feature | Direction | Notes |
|---|---|---|
| Notifications | phone → Mac | Posted/removed notifications mirrored live and on connect; group summaries and btether's own foreground notification skipped. Android 15+ hides OTP/2FA content from non-trusted listeners (system privacy rule). |
| Notification reply / dismiss | Mac → phone | Inline reply uses `RemoteInput` on the notification's reply action; dismiss uses `NotificationListenerService.cancelNotification(key)`. |
| Clipboard | Mac → phone | Automatic; written with `ClipboardManager.setPrimaryClip` and marked as remote. |
| Clipboard | phone → Mac | Automatic while the btether app has window focus (e.g. switch back to it), one tap on **Send clipboard** in the ongoing notification / Setup screen, or fully automatic in the background when the optional btether keyboard is selected as the default IME. Android 10+ allows background clipboard reads only for the focused app or the selected keyboard (not for ordinary apps, FGSs or accessibility services); keeping Gboard selected keeps the focused/one-tap paths. |
| Keyboard (IME) | phone | Optional minimal QWERTY keyboard (`BtetherIme`, enable/select in the Setup screen's Keyboard section). Selecting it turns on background clipboard auto-sync; switch back to Gboard any time. |
| Media | both ways | Phone playback state and metadata → Mac (single active player named `btether`: title, artist, album, playing, position, length, capabilities, album art). Album art is downscaled to ≤512px JPEG and fetched by the Mac over the KDE payload side channel (TLS to the phone's one-shot payload listener). Mac → phone `Play`, `Pause`, `PlayPause`, `Next`, `Previous`, `Stop`. |
| Files | both ways | Phone → Mac: share from any app via the Android share sheet (**btether** target) — files stream to the Mac's `~/Downloads`, shared text/links go to the Mac clipboard + banner. Mac → phone: `btether sendfile <path>` lands in `Android/data/com.vedantdadhich.btether/files/received/`. Transfers use the KDE payload side channel (one-shot TLS listener per file, streamed in chunks, never buffered whole). |
| Send clipboard shortcuts | phone | Quick Settings tile ("Send clipboard", add via QS Edit) and a home-screen widget button — both launch the transparent clipboard reader without opening the app. The ongoing service notification also has a **Send clipboard** action. |
| Battery | phone → Mac | Snapshot on every connect and updates on change (charge, charging). |
| Find phone | Mac → phone | Plays the alarm/ringtone on the alarm stream, looping, 60 s timeout; stop from the notification's **Stop ring** action. |
| Ping | Mac → phone | Shows a toast. |
| Discovery | LAN | UDP 1716 identity broadcast every 4 s while disconnected (limited + interface broadcasts), so the Mac updates `peer_ip` automatically. |
| Setup | phone UI | Status, permission shortcuts, start/stop, device ID / certificate fingerprint / copyable `peer_id`/`peer_fp`/`peer_ip` config, optional Mac pin, native core test, start on boot, battery-optimization request. |

Out of scope in v0: SMS, contacts, SFTP, remote input/mousepad, lock/mute, OTP
detection on the phone (the Mac side still does OTP detection on mirrored notifications), multi-Mac
support, phone-side pairing screens.

## Install and connect

```sh
adb install -r btether-debug.apk
```

Or build it first (below). Then on the phone:

1. Open **btether** and allow notifications (`POST_NOTIFICATIONS`, Android 13+).
2. **Grant notification access** → enable btether.
3. **Ignore battery optimization** → allow (keeps the foreground service alive in Doze). On
   Nothing OS also allow unrestricted background activity if asked.
4. Tap **Start btether service**. The ongoing notification has **Send clipboard**, **Stop ring**,
   **Stop**. Tick **Start on boot** so the service also returns after a reboot. After this
   one-time setup the app keeps working from the background — removing it from Recents does
   not stop the foreground service, and it restarts itself after reboot/unlock.
5. Optional, for fully automatic background clipboard sync: in the Setup screen's Keyboard
   section tap **Open keyboard settings**, enable **btether**, then **Choose keyboard** and
   select btether. Keeping Gboard selected keeps the focused/one-tap clipboard paths instead.
6. Tap **Copy Mac config**, or read the three lines shown. They are literal `key=value` lines:
   `peer_id=<phone deviceId>`, `peer_fp=<phone cert SHA-256>`, `peer_ip=<phone Wi-Fi IPv4>`
   (plus keep your existing `device_id`/`device_name`). Copy them into `~/.config/btether/config`
   on the Mac and restart `btether.app`.
7. Same Wi-Fi LAN. The phone listens on TCP 1716; the Mac dials it (or discovers it via UDP 1716).
   Disable/uninstall KDE Connect Android on this phone: only one app can own port 1716.

If the Mac cannot reach the phone, it retries its outbound dial. While disconnected, the phone
also broadcasts its `kdeconnect.identity` over UDP 1716 every 4 s; the Mac daemon learns the
phone's current IP from the UDP source address and dials it, so DHCP changes do not require
editing `peer_ip` again. Discovery also unicasts to the Mac’s last-known IP (stored on every
successful connection), so it works even when the AP doesn’t relay broadcast between bands.

### Trust and pinning

- The phone identity is an EC P-256 key + self-signed certificate in `AndroidKeyStore`
  (alias `btether-<deviceId>`, `allowBackup=false`). The Mac pins it with `peer_fp` and checks the
  post-TLS `deviceId`; the Mac daemon's wrong-cert/wrong-ID checks reject mismatches.
- The Mac certificate is pinned on the phone. With an empty pin, the first Mac that completes a
  mutual TLS handshake is pinned automatically (trust on first use, shown in SetupActivity and
  status). Later connections must present that same certificate; a mismatch aborts the TLS
  handshake before any identity/notification/clipboard is sent. **Clear** forgets the pin.
- TLS roles are inverted like KDE Connect: the TCP initiator (Mac) runs TLS as server; the TCP
  acceptor (phone) runs TLS as client and presents the AndroidKeyStore client certificate.
- There is no pairing screen yet; initial trust is manual config (`peer_fp`) + TOFU/pin on the
  phone. Do not expose port 1716 to untrusted networks until a QR/SAS pairing flow replaces it.
- No fixed IP is required after pairing: the phone broadcasts its identity over UDP 1716 while
  disconnected, the Mac learns its current address from the broadcast source, dials it, verifies
  the pinned certificate, and persists the learned `peer_ip` (plus any adopted `peer_id`/`peer_fp`)
  back to `~/.config/btether/config`. To pair a different phone, run `btether pair` on the Mac
  (or Settings → **Pair New Phone**): pairing state is cleared, and the first btether device to
  connect afterwards is adopted and persisted automatically.
- Reachability across networks: install **Tailscale** on the Mac (standalone app) and the phone
  (Play Store), sign both into the same tailnet, then set `peer_alt=<phone magic-DNS name or its
  100.x tailnet IP>` in the Mac config. The daemon dials the LAN address first and falls back to
  `peer_alt` whenever the LAN address is unreachable (phone on cellular, Mac elsewhere); UDP
  discovery never overwrites `peer_alt`. Exempt Tailscale from battery optimization on the phone.

## Build

Requirements: JDK 17+ (compiles Java 8 bytecode), Android SDK with platform `android-36` and
build-tools `36.0.0`, NDK r28+ (`ANDROID_HOME` defaults to `~/Library/Android/sdk`), and Blood
0.0.20+ for the core. No Gradle or AndroidX.

```sh
./build-core.sh          # Blood: check + 13 tests + android-arm64 cdylib -> libbtether.so
./build-apk.sh           # javac -> d8 -> aapt2 link -> zip -> zipalign -P 16 -> apksigner
# -> build/btether-debug.apk and ./btether-debug.apk

./test/helper/build-helper.sh   # test-only MediaSession + replyable-notification helper APK
```

`build-apk.sh` packages the existing `libbtether.so`; it does not run Blood. Run `build-core.sh`
after changing the core. `test/helper/build-helper.sh` builds a separate debug test app; it is not
part of `btether-debug.apk`.

APK notes: minSdk 28, targetSdk 36, arm64-v8a only; debug-signed (APK Signature Scheme v3);
`.so` LOAD segments are 16 KiB aligned and `zipalign -P 16` is used. Launcher icon is generated
from the Mac app icon (`android/res/mipmap-*`).

## Architecture

```
Java glue (Android framework)                    Blood core (libbtether.so, arm64-v8a)
-------------------------------------------      ---------------------------------------------
SetupActivity                                    ws/apps/btether/src/engine.blood
BootReceiver                                       JSON escaping, packet builders, KDE v8 dispatch
BtetherService (connectedDevice FGS)               event -> send/action envelopes, dedupe state
Transport (TCP 1716 + UDP discovery)             ws/apps/btether/src/btether.blood
NotificationService (NLS + MediaSessionManager)     JNI exports, per-handle std.hot state
ClipboardReadActivity (focus trampoline)         ws/apps/btether/src/glue.c
Identity (AndroidKeyStore EC P-256)                64-slot positive-token handle table
BloodCore.java (JNI declarations)
```

- **Blood core** owns protocol framing/JSON, packet parsing/building, clipboard/notification/media
  parsing, battery/media dedupe, and envelope generation. It is a push API, not a network thread:
  `nativeOnPacket(handle, lineBytes)` and `nativeOnEvent(handle, eventBytes)` return
  `{"send":["<packet line>",...],"actions":[{...}]}`.
- **Java glue** owns everything the Android framework requires: manifest components, permissions,
  foreground service lifecycle, `NotificationListenerService`, `RemoteInput`, `MediaSessionManager`,
  `ClipboardManager`, `BatteryManager`, notification channels, ringtone playback, TLS sockets and
  AndroidKeyStore. `Transport` uses `SSLSocket` client mode over the accepted socket (role
  inversion); `PinTrustManager` pins the Mac leaf SHA-256 and pins on first use.
- **Threading:** `std.hot` boxes in Blood are thread-affine. All native calls therefore run on one
  `btether-core` executor thread in FIFO order; socket threads only enqueue packet tasks and
  framework callbacks enqueue event JSON. This also serializes the non-thread-safe Blood state.
- **AndroidKeyStore + Conscrypt:** the key is generated with `DIGEST_NONE` in addition to
  SHA-256/384/512. Conscrypt's TLS 1.2 ECDSA path signs a precomputed digest with
  `NONEwithECDSA`; without `DIGEST_NONE` Android 16 Keystore rejects it with
  `INCOMPATIBLE_DIGEST`.

## Verification

Emulator checks below were run on an AOSP Android 16 (API 36) arm64 emulator, not only on the JVM:

- `blood test .` in `ws/apps/btether`: **13/13** core tests.
- `python3 test/emulator_e2e.py`: **42/42** checks against the installed arm64 APK and a mock Mac
  doing role-inverted mutual TLS with client-certificate verification. Covers service/FGS
  startup, AndroidKeyStore TLS cert, identity/battery/media/notification snapshots, UDP discovery
  bind, Play/Pause/PlayPause/Next/Previous through a real `MediaSession`, inline reply through a
  real `RemoteInput` notification, Mac-initiated dismiss (and `isCancel` back), Mac→Android
  clipboard write, Android→Mac clipboard on focus, live shell notification mirror/cancel, find
  phone start/stop, battery 54% discharging update.
- `python3 test/pin_test.py`: **5/5** checks — correct pin accepted, mismatching Mac certificate
  rejected during TLS, no connected state, recovery after fixing the pin.
- Also validated once against the real Mac `btether` daemon in an isolated temporary `HOME` (fresh
  Mac identity, TCP proxy to the emulator): real connection, battery/media/notifications,
  Play/Pause/Next/Previous, inline reply, dismiss, clipboard both ways (host pasteboard matched),
  find-phone ring/stop.

Tests use `test/mock_mac.py` (requires Python `cryptography` and `pyopenssl`).

Also verified on a physical **CMF by Nothing Phone 1 (Android 16)** against the real Mac daemon:
live notifications (incl. OTP copy on the Mac), clipboard both ways (focused path; background
path correctly does not sync while Gboard is the selected keyboard), media Play/Pause/Next/
Previous, inline reply, dismiss, ping toast and find-phone ring. The foreground service kept
running (same PID) after the app was removed from Recents and delivered a notification
afterwards, and after a reboot it autostarted via `BOOT_COMPLETED` (post-unlock) and reconnected
to the Mac without the app ever being opened. KDE Connect Android was uninstalled from the phone
and replaced by this app.
Album art was verified with a real playing session: the artwork (300×300 JPEG) is fetched by
the Mac over the payload side channel and saved as `~/.cache/btether/albumart.img` for the
popover/window thumbnail. File sharing was likewise verified both ways on the CMF: a
share-sheet file (content URI) arrived byte-identical in `~/Downloads`, shared text landed on
the Mac clipboard, and a Mac `sendfile` arrived byte-identical in the phone's `received/`. The QS tile service and widget provider are registered on-device;
their tap target is the same transparent clipboard reader proven via the service notification's
**Send clipboard** action. Re-verified after the optimization pass (artwork fingerprint/key
caching without retaining source bitmaps or re-encoding unchanged art, cached package labels,
WebP launcher icons — APK 185,547 bytes — and a leaner Mac UI loop with one state read per
iteration and a 100 ms poll): Mac mock suite PASS, capability guards, notification
mirror/dismiss, clipboard both ways and artwork fetch (one encode per distinct artwork, cache
hits after) all live-checked on the phone.

## Blood on Android — findings

- Blood compiled and ran as an Android `cdylib` through JNI without compiler changes once the
  local workspace and `pkg/jni` were set up. The installed 0.0.20 compiler only needed the app's
  local workspace packages; no Gradle is required to build a signed APK with `aapt2`/`d8`/`apksigner`.
- The protocol core is comfortable in Blood (~650 lines including JSON escaping and packet
  builders). Android's framework services, permissions, notifications, media sessions, clipboard
  and TLS glue are Java-side; Blood's Android backend is best treated as the protocol/state layer,
  not as a replacement for Android framework components.
- Sharp edges: `std.hot` is thread-affine (drove the single-thread executor design),
  `AndroidKeyStore` needs `DIGEST_NONE` for Conscrypt TLS, and the installed 0.0.20 linker hides
  C-defined `ANativeActivity_onCreate` (not used by this app; only relevant if using `ui.android`).
  `pkg/jni` is low-level and omits some JNI calls, so the bridge keeps data in `byte[]` JSON and
  never calls Java from arbitrary Blood threads.

## Layout

```
build-core.sh, build-apk.sh          core build + APK packaging
btether-debug.apk                    ready-to-install debug APK (output of build-apk.sh)
libbtether.so                        generated core cdylib (output of build-core.sh)
ws/workspace.blood, ws/pkg/jni/      copied Blood workspace + pkg/jni dependency
ws/apps/btether/                     Blood package: engine.blood, btether.blood, glue.c, tests
android/AndroidManifest.xml          components + permissions
android/java/com/vedantdadhich/btether/
  SetupActivity.java                 setup/status/config UI
  BtetherService.java                foreground service, core executor, actions, battery, ring,
                                     keep-alive WakeLock + low-latency Wi-Fi lock (screen-off)
  Transport.java                     TCP/UDP transport, role-inverted TLS, UDP discovery
  NotificationService.java           NLS mirror/reply/dismiss + media controller tracking
  Identity.java                      AndroidKeyStore EC P-256 identity + fingerprints
  BloodCore.java                     JNI declarations + envelope parsing
  ClipboardReadActivity.java         focused clipboard read trampoline
  ClipboardTileService.java          QS tile: tap sends clipboard to the Mac
  ClipboardWidgetProvider.java       home-screen widget button: same
  BtetherIme.java                    optional btether keyboard (IME) for background clipboard
  BootReceiver.java, AppState.java
android/res/mipmap-*/                launcher icons
android/res/xml/method.xml           IME subtype declaration
test/mock_mac.py                     role-inverted mock Mac (mutual TLS)
test/emulator_e2e.py                 full on-device/emulator E2E
test/pin_test.py                     fail-closed pin test
test/helper/                         test-only MediaSession + replyable notification app
```

`ws/pkg/jni` is vendored from the Blood project under the MIT License (see
`ws/pkg/jni/LICENSE`); the rest of btether is GPL-2.0.
