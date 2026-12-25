#!/usr/bin/env python3
"""End-to-end test: real btether Android APK on an Android 16 emulator vs a mock Mac.

Prerequisites:
  * Android 16 (API 36) arm64 emulator running, serial from $ANDROID_SERIAL (default emulator-5554)
  * Python packages: cryptography, pyopenssl (test/mock_mac.py)
  * run from the btether-android repo root; builds must already exist in build/ and
    test/helper/build/helper.apk

What it verifies (against the installed APK, not a host mock):
  * Blood core loads on Android arm64, JNI event/packet bridge works from service threads
  * TCP 1716 accept + role-inverted mutual TLS using an AndroidKeyStore EC P-256 client cert
  * kdeconnect.identity, battery snapshot, MPRIS state, notification mirroring
  * Mac -> Android media commands (Play/Pause/Next/Previous) through MediaSessionManager
  * Mac -> Android inline notification reply (RemoteInput) and notification dismiss
  * Mac -> Android clipboard write (verified by focused reader) and Android -> Mac clipboard
  * shell notification mirror + removal event; find-phone ring start/stop (optional)
"""
from __future__ import annotations

import argparse
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "test"))
from mock_mac import MockMac  # noqa: E402

PKG = "com.vedantdadhich.btether"
HELPER = "com.vedantdadhich.btether.helper"
SERVICE = PKG + "/.BtetherService"
NLS = PKG + "/.NotificationService"
SETUP = PKG + "/.SetupActivity"
HELPER_ACT = HELPER + "/.TestActivity"
ADB = os.environ.get("ADB", "/opt/homebrew/bin/adb")
SERIAL = os.environ.get("ANDROID_SERIAL", "emulator-5554")
PORT = int(os.environ.get("E2E_PORT", "21716"))

results: list[tuple[bool, str]] = []
battery_emu_ok = False


def check(cond: bool, msg: str, detail: str = "") -> bool:
    results.append((bool(cond), msg))
    line = ("PASS  " if cond else "FAIL  ") + msg
    if detail and not cond:
        line += "\n      " + detail.replace("\n", "\n      ")
    print(line, flush=True)
    return bool(cond)


def adb(*args: str, timeout: float = 30.0, check_rc: bool = False) -> str:
    p = subprocess.run(
        [ADB, "-s", SERIAL, *args], capture_output=True, text=True, timeout=timeout
    )
    out = (p.stdout or "") + (p.stderr or "")
    if check_rc and p.returncode != 0:
        raise RuntimeError(f"adb {' '.join(args)} failed ({p.returncode}): {out}")
    return out


def shell(*args: str, timeout: float = 20.0) -> str:
    # adb shell joins its args with spaces and hands the string to sh on the device; quote
    # every argument so titles/clipboard text containing spaces or ✓ survive intact.
    return adb("shell", " ".join(shlex.quote(str(a)) for a in args), timeout=timeout)


def logcat_clear() -> None:
    adb("logcat", "-c")


def logcat(*tags: str) -> str:
    specs: list[str] = []
    for t in tags:
        specs += ["-s", f"{t}:*"]
    return adb("logcat", "-d", "-v", "time", *specs)


def wait_log(needle: str, tags: tuple[str, ...], timeout: float = 5.0) -> str:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        last = logcat(*tags)
        if needle in last:
            return last
        time.sleep(0.2)
    return last


def wait_log_absent(needle: str, tags: tuple[str, ...], timeout: float = 3.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle not in logcat(*tags):
            return True
        time.sleep(0.2)
    return needle not in logcat(*tags)


def dump_ui() -> str:
    for _ in range(3):
        shell("uiautomator", "dump", "/sdcard/ui.xml", timeout=15)
        xml = shell("cat", "/sdcard/ui.xml", timeout=10)
        if "<hierarchy" in xml:
            return xml
        time.sleep(0.3)
    return ""


def find_text_bounds(xml: str, label: str):
    # Avoid regex over XML attributes with escaped quotes by walking XML for text/bounds.
    try:
        root = ET.fromstring(xml)
    except Exception:
        return None
    for node in root.iter("node"):
        if node.get("text") == label:
            m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.get("bounds", ""))
            if m:
                x1, y1, x2, y2 = map(int, m.groups())
                return ((x1 + x2) // 2, (y1 + y2) // 2)
    return None


def tap_text(label: str, max_swipes: int = 6) -> bool:
    for direction in ("up", "down"):
        for _ in range(max_swipes):
            xml = dump_ui()
            pos = find_text_bounds(xml, label)
            if pos:
                shell("input", "tap", str(pos[0]), str(pos[1]))
                return True
            if direction == "up":
                shell("input", "swipe", "540", "1900", "540", "650", "250")
            else:
                shell("input", "swipe", "540", "650", "540", "1900", "250")
            time.sleep(0.25)
    return False


def wait_for_logcat_contains(needles: list[str], timeout: float = 8.0) -> str:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        last = logcat("btether", "btether-transport", "btether-core", "btether-nls")
        if all(n in last for n in needles):
            return last
        time.sleep(0.2)
    return last


# --------------------------------------------------------------------------- mock helpers


def drain_quiet(m: MockMac, quiet: float = 0.35, cap: float = 2.0) -> list[dict]:
    out: list[dict] = []
    deadline = time.monotonic() + cap
    while time.monotonic() < deadline:
        p = m.recv_packet(quiet)
        if p is None:
            break
        out.append(p)
    return out


def wait_packet(m: MockMac, pred, timeout: float = 6.0) -> tuple[dict | None, list[dict]]:
    seen: list[dict] = []
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        p = m.recv_packet(min(0.3, max(0.02, deadline - time.monotonic())))
        if p is None:
            continue
        seen.append(p)
        if pred(p):
            return p, seen
    return None, seen


def is_type(p: dict | None, kind: str) -> bool:
    return bool(p) and p.get("type") == kind


def body(p: dict | None) -> dict:
    return (p or {}).get("body") or {}


def short(p: dict) -> str:
    import json

    return json.dumps(p, ensure_ascii=False)


# --------------------------------------------------------------------------- phases


def clear_phone_pin() -> None:
    """Forget mac_fp so this test always starts from first-use pinning of the mock Mac cert.

    Call only while the btether process is force-stopped (otherwise SharedPreferences in memory
    would overwrite the edited XML).
    """
    xml = shell("run-as", PKG, "cat", "shared_prefs/btether.xml")
    if 'name="mac_fp"' not in xml:
        return
    xml = re.sub(r'\s*<string name="mac_fp">[^<]*</string>', "", xml)
    with tempfile.NamedTemporaryFile("w", suffix=".xml", delete=False) as f:
        f.write(xml)
        tmp = f.name
    adb("push", tmp, "/data/local/tmp/btether-e2e-prefs.xml")
    shell("run-as", PKG, "sh", "-c",
          "cat /data/local/tmp/btether-e2e-prefs.xml > shared_prefs/btether.xml")
    adb("shell", "rm", "-f", "/data/local/tmp/btether-e2e-prefs.xml")
    left = shell("run-as", PKG, "cat", "shared_prefs/btether.xml")
    if 'name="mac_fp"' in left:
        raise RuntimeError("mac_fp still present after clearing prefs")


def force_stop(pkg: str) -> None:
    shell("am", "force-stop", pkg)
    for _ in range(30):
        if not shell("pidof", pkg).strip():
            return
        time.sleep(0.1)


def prepare() -> None:
    adb("forward", f"tcp:{PORT}", "tcp:1716")
    force_stop(PKG)
    force_stop(HELPER)
    time.sleep(0.3)  # let the dead process finish any SharedPreferences flush
    clear_phone_pin()
    shell("pm", "grant", PKG, "android.permission.POST_NOTIFICATIONS")
    shell("pm", "grant", HELPER, "android.permission.POST_NOTIFICATIONS")
    shell("cmd", "notification", "allow_listener", NLS)
    time.sleep(0.4)

    logcat_clear()
    shell("am", "start", "-n", SETUP)
    time.sleep(1.2)
    ok = tap_text("Start btether service")
    logs = wait_for_logcat_contains(["listening on 0.0.0.0:1716", "Blood core ready"], 8.0)
    check(ok and "listening on 0.0.0.0:1716" in logs,
          "service starts, Blood core loads, TLS listens on 1716",
          logs[-2000:])
    check("nativeVersion=1" in logs,
          "nativeVersion() reports 1 on the arm64 Blood core", logs[-1200:])
    check("UDP discovery advertising from port 1716" in logs,
          "KDE Connect UDP discovery thread advertises identity from port 1716", logs[-1500:])

    logcat_clear()
    shell("am", "start", "-n", HELPER_ACT)
    logs = wait_log("HELPER_NOTIFICATION_POSTED", ("BTETHER_HELPER",), 5.0)
    check("HELPER_MEDIA_SESSION_ACTIVE" in logs and "HELPER_NOTIFICATION_POSTED" in logs,
          "test helper owns a MediaSession and posts a replyable notification", logs[-1000:])
    time.sleep(0.5)


def phase_connect() -> tuple[MockMac, dict]:
    m = MockMac(port=PORT)
    m.connect()
    check(bool(m.phone_fingerprint) and re.fullmatch(r"([0-9a-f]{2}:){31}[0-9a-f]{2}", m.phone_fingerprint) is not None,
          "mutual TLS handshakes with AndroidKeyStore client cert; phone cert SHA-256 seen",
          f"fp={m.phone_fingerprint!r}")
    m.connect_burst()

    seen: list[dict] = []
    got = {"identity": False, "battery": False, "media_song": False, "playerlist": False,
           "notif_helper": False}
    helper_notif: dict = {}
    helper_reply_id = ""
    initial_battery: dict = {}
    deadline = time.monotonic() + 7.0
    while time.monotonic() < deadline and not all(got.values()):
        p = m.recv_packet(0.3)
        if p is None:
            continue
        seen.append(p)
        t = p.get("type")
        b = p.get("body") or {}
        if t == "kdeconnect.identity" and b.get("deviceId"):
            got["identity"] = True
        elif t == "kdeconnect.battery" and "currentCharge" in b:
            got["battery"] = True
            initial_battery = b
        elif t == "kdeconnect.mpris" and b.get("title") == "Test Song":
            got["media_song"] = True
        elif t == "kdeconnect.mpris" and b.get("playerList") == ["btether"]:
            got["playerlist"] = True
        elif t == "kdeconnect.notification" and b.get("title") == "Helper message":
            got["notif_helper"] = True
            helper_notif = b
            helper_reply_id = b.get("requestReplyId", "") or helper_reply_id

    check(got["identity"], "phone sends kdeconnect.identity over TLS", "\n".join(map(short, seen)))
    ident = next((p["body"] for p in seen if p.get("type") == "kdeconnect.identity"), {})
    check(ident.get("protocolVersion") == 8 and ident.get("deviceType") == "phone"
          and "kdeconnect.notification.reply" in ident.get("incomingCapabilities", [])
          and "kdeconnect.battery" in ident.get("outgoingCapabilities", []),
          "identity advertises protocol v8 + narrow btether capability subset", short(ident))
    if battery_emu_ok:
        check(got["battery"] and initial_battery.get("currentCharge") == 54
              and initial_battery.get("isCharging") is False,
              "battery snapshot reflects emulator change (54%, discharging) after reconnect",
              short(initial_battery) + "\n" + "\n".join(map(short, seen)))
    else:
        check(got["battery"], "battery snapshot arrives on connect and re-connect (dedupe reset)",
              "\n".join(map(short, seen)))
    check(got["media_song"], "media state for helper's MediaSession mirrored on connect",
          "\n".join(map(short, seen)))
    check(got["playerlist"], "Mac MPRIS player-list query answered with ['btether']",
          "\n".join(map(short, seen)))
    check(got["notif_helper"] and bool(helper_reply_id),
          "helper notification mirrored with requestReplyId for inline reply",
          "\n".join(map(short, seen)))
    if got["notif_helper"]:
        check(helper_notif.get("appName") == "btether test helper"
              and helper_notif.get("text") == "Reply to me" and helper_notif.get("silent") is False,
              "notification fields (appName/text/silent) are populated", short(helper_notif))
    # There may be one duplicate from the explicit notification.request; drain before commands.
    drain_quiet(m, 0.3, 1.5)
    return m, helper_notif


def phase_media(m: MockMac) -> None:
    def expect_media(label: str, action: str, pred, helper_log: str) -> None:
        drain_quiet(m, 0.35, 1.5)
        logcat_clear()
        m.send_packet("kdeconnect.mpris.request", {"player": "btether", "action": action})
        p, seen = wait_packet(m, lambda q: q.get("type") == "kdeconnect.mpris" and pred(q.get("body") or {}), 6.0)
        logs = wait_log(helper_log, ("BTETHER_HELPER",), 3.0)
        detail = "seen=" + "\n".join(map(short, seen)) + "\nhelper logs:\n" + logs[-800:]
        check(p is not None, label, detail)
        if p is not None:
            b = p["body"]
            check(b.get("player") == "btether", label + " (player=btether)", short(p))
        check(helper_log in logs, label + f" reached helper ({helper_log})", detail)

    expect_media("MPRIS Play -> helper onPlay, phone reports isPlaying=true",
                 "Play", lambda b: b.get("isPlaying") is True and b.get("title") == "Test Song",
                 "HELPER_MEDIA_PLAY")
    expect_media("MPRIS Pause -> helper onPause, phone reports isPlaying=false",
                 "Pause", lambda b: b.get("isPlaying") is False and b.get("title") == "Test Song",
                 "HELPER_MEDIA_PAUSE")
    expect_media("MPRIS Next -> helper skipToNext, metadata updates",
                 "Next", lambda b: b.get("title") == "Test Song 2" and b.get("isPlaying") is True,
                 "HELPER_MEDIA_NEXT")
    expect_media("MPRIS Previous -> helper skipToPrevious, metadata returns",
                 "Previous", lambda b: b.get("title") == "Test Song" and b.get("isPlaying") is True,
                 "HELPER_MEDIA_PREV")
    # PlayPause toggle while playing -> Pause
    expect_media("MPRIS PlayPause while playing toggles to pause",
                 "PlayPause", lambda b: b.get("isPlaying") is False, "HELPER_MEDIA_PAUSE")
    expect_media("MPRIS PlayPause while paused toggles to play",
                 "PlayPause", lambda b: b.get("isPlaying") is True, "HELPER_MEDIA_PLAY")


def phase_reply_dismiss(m: MockMac, helper_notif: dict) -> None:
    key = helper_notif.get("id", "")
    # Android may rebind NotificationListenerService a few seconds after it is enabled; each
    # binding announces active notifications with fresh ephemeral replyIds. Ask for a sync and
    # reply with the newest Helper message notification, like the Mac UI's latest stored entry.
    drain_quiet(m, 0.3, 1.0)
    m.send_packet("kdeconnect.notification.request", {"request": True})
    fresh, _ = wait_packet(
        m,
        lambda q: q.get("type") == "kdeconnect.notification"
        and (q.get("body") or {}).get("title") == "Helper message"
        and bool((q.get("body") or {}).get("requestReplyId")),
        4.0,
    )
    if fresh:
        helper_notif = fresh["body"]
        key = helper_notif.get("id", key)
    reply_id = helper_notif.get("requestReplyId", "")
    time.sleep(0.3)
    drain_quiet(m, 0.2, 0.8)
    logcat_clear()
    message = "Hi from Mac ✓"
    m.send_packet("kdeconnect.notification.reply", {"requestReplyId": reply_id, "message": message})
    logs = wait_log("HELPER_REPLY=" + message, ("BTETHER_HELPER", "btether-nls", "btether"), 5.0)
    check("HELPER_REPLY=" + message in logs, "Mac inline reply reaches notification RemoteInput", logs[-1800:])

    drain_quiet(m, 0.3, 1.0)
    m.send_packet("kdeconnect.notification.request", {"cancel": key})
    p, seen = wait_packet(
        m,
        lambda q: q.get("type") == "kdeconnect.notification"
        and (q.get("body") or {}).get("isCancel") is True
        and (q.get("body") or {}).get("id") == key,
        6.0,
    )
    check(p is not None, "Mac dismiss -> phone cancels notification and reports isCancel back",
          "\n".join(map(short, seen)))
    dumpsys = shell("dumpsys", "notification", "--noredact")
    check("pkg=com.vedantdadhich.btether.helper" not in dumpsys or "id=4242" not in dumpsys,
          "helper notification is gone from Android notification manager", dumpsys[:1200])


def phase_clipboard(m: MockMac) -> None:
    drain_quiet(m, 0.3, 1.0)
    mac_text = "Mac clipboard ✓ 123"
    m.send_packet("kdeconnect.clipboard", {"content": mac_text})
    time.sleep(0.8)  # core -> main thread -> ClipboardManager.setPrimaryClip

    logcat_clear()
    shell("input", "keyevent", "KEYCODE_HOME")
    time.sleep(0.5)
    shell("am", "start", "-n", HELPER_ACT)
    logs = wait_log("HELPER_CLIPBOARD=" + mac_text, ("BTETHER_HELPER",), 5.0)
    check("HELPER_CLIPBOARD=" + mac_text in logs,
          "Mac -> Android clipboard written; focused helper reads exact UTF-8 text", logs[-1200:])

    phone_text = f"Phone clipboard {int(time.time())} ✓ 456"
    logcat_clear()
    # A standard-launch activity that is already in front only receives "brought to front";
    # restart it so the new intent (--es copy) and onCreate run.
    shell("am", "force-stop", HELPER)
    time.sleep(0.3)
    shell("am", "start", "-n", HELPER_ACT, "--es", "copy", phone_text)
    logs = wait_log("HELPER_SET_CLIP=" + phone_text, ("BTETHER_HELPER",), 5.0)
    check("HELPER_SET_CLIP=" + phone_text in logs, "helper copies new text on Android", logs[-800:])

    # Switch to btether SetupActivity: while focused it reads the clipboard and feeds Blood.
    shell("am", "start", "-n", SETUP)
    p, seen = wait_packet(
        m,
        lambda q: q.get("type") == "kdeconnect.clipboard" and (q.get("body") or {}).get("content") == phone_text,
        6.0,
    )
    check(p is not None, "Android -> Mac clipboard sent while btether is focused", "\n".join(map(short, seen)))


def phase_shell_notification(m: MockMac) -> None:
    drain_quiet(m, 0.3, 1.0)
    title = "Shell Title E2E"
    text = "Shell body E2E"
    shell("cmd", "notification", "post", "-t", title, "btethere2e", text)
    p, seen = wait_packet(
        m,
        lambda q: q.get("type") == "kdeconnect.notification"
        and (q.get("body") or {}).get("title") == title
        and (q.get("body") or {}).get("text") == text,
        6.0,
    )
    check(p is not None, "new Android notification is mirrored live to Mac", "\n".join(map(short, seen)))
    key = (p.get("body") or {}).get("id") if p else ""
    if key:
        m.send_packet("kdeconnect.notification.request", {"cancel": key})
        time.sleep(1.0)
        p2, seen2 = wait_packet(
            m,
            lambda q: q.get("type") == "kdeconnect.notification"
            and (q.get("body") or {}).get("isCancel") is True
            and (q.get("body") or {}).get("id") == key,
            5.0,
        )
        check(p2 is not None, "removing that Android notification sends isCancel to Mac",
              "\n".join(map(short, seen2)))


def phase_findphone(m: MockMac) -> None:
    drain_quiet(m, 0.3, 1.0)
    logcat_clear()
    m.send_packet("kdeconnect.findmyphone.request", {})
    logs = wait_log("find-phone ring started", ("btether",), 5.0)
    check("find-phone ring started" in logs, "Mac find-phone request starts the alarm ringer", logs[-1000:])
    dumpsys = shell("dumpsys", "notification", "--noredact")
    has_ringing = "RINGING" in dumpsys
    check(has_ringing, "foreground notification shows RINGING while find-phone is active", dumpsys[:1200])
    # Stop via the same service action the notification's "Stop ring" button uses. The service
    # is not exported, so invoke it as the app UID through run-as (debug build) with --user 0.
    out = shell("run-as", PKG, "am", "startservice", "--user", "0", "-n", SERVICE,
                "-a", "com.vedantdadhich.btether.action.STOP_RING")
    logs = wait_log("find-phone ring stopped", ("btether",), 5.0)
    stop_ok = "find-phone ring stopped" in logs
    check(stop_ok, "Stop ring action stops the find-phone ringer", out[-400:] + "\n" + logs[-1200:])
    time.sleep(0.3)
    dumpsys2 = shell("dumpsys", "notification", "--noredact")
    check("RINGING" not in dumpsys2, "foreground notification no longer shows RINGING after stop", dumpsys2[:1200])


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--skip-findphone", action="store_true")
    ap.add_argument("--no-prepare", action="store_true", help="reuse an already-running service")
    args = ap.parse_args()

    global battery_emu_ok
    if not args.no_prepare:
        prepare()
        try:
            adb("emu", "power", "ac", "off")
            adb("emu", "power", "status", "discharging")
            adb("emu", "power", "capacity", "54")
            time.sleep(0.8)
            battery_emu_ok = True
        except Exception as ex:
            print("battery emulator console unavailable:", ex)
    m, helper_notif = phase_connect()
    try:
        phase_media(m)
        phase_reply_dismiss(m, helper_notif)
        phase_clipboard(m)
        phase_shell_notification(m)
        if not args.skip_findphone:
            phase_findphone(m)
    finally:
        try:
            m.close()
        except Exception:
            pass
        if battery_emu_ok:
            try:
                adb("emu", "power", "ac", "on")
                adb("emu", "power", "status", "charging")
                adb("emu", "power", "capacity", "100")
            except Exception:
                pass

    failed = [msg for ok, msg in results if not ok]
    print(f"\n{len(results) - len(failed)}/{len(results)} checks passed", flush=True)
    if failed:
        print("FAILED:")
        for f in failed:
            print(" -", f)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
