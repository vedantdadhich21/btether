#!/usr/bin/env python3
"""Fail-closed certificate pin test for the btether Android app (emulator or device).

Runs after (or independently of) build/APK install. Requires the service to be startable via
SetupActivity and the mock Mac certificate at test/.mock-mac/cert.pem (created by mock_mac.py).

  1. Read the app's SharedPreferences and remember the currently pinned mock Mac fingerprint.
  2. Replace mac_fp with an all-zero bogus pin, restart the service, and prove TLS is rejected
     (no phone identity is sent, Mac handshake fails, phone logs connection ended).
  3. Restore the correct pin, restart, and prove TLS succeeds and identity arrives.
"""
from __future__ import annotations

import hashlib
import re
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "test"))
import emulator_e2e as e  # noqa: E402
from mock_mac import MockMac  # noqa: E402
from cryptography import x509  # noqa: E402
from cryptography.hazmat.primitives import serialization  # noqa: E402


def mock_fp() -> str:
    pem = ROOT / "test" / ".mock-mac" / "cert.pem"
    cert = x509.load_pem_x509_certificate(pem.read_bytes())
    der = cert.public_bytes(serialization.Encoding.DER)
    return ":".join(f"{b:02x}" for b in hashlib.sha256(der).digest())


def read_prefs() -> str:
    return e.shell("run-as", e.PKG, "cat", "shared_prefs/btether.xml")


def write_prefs(xml: str) -> None:
    with tempfile.NamedTemporaryFile("w", suffix=".xml", delete=False) as f:
        f.write(xml)
        tmp = f.name
    e.adb("push", tmp, "/data/local/tmp/btether-prefs.xml")
    e.shell("run-as", e.PKG, "sh", "-c", "cat /data/local/tmp/btether-prefs.xml > shared_prefs/btether.xml")
    e.adb("shell", "rm", "-f", "/data/local/tmp/btether-prefs.xml")


def start_service() -> None:
    e.force_stop(e.PKG)
    e.force_stop(e.HELPER)
    time.sleep(0.3)
    e.shell("pm", "grant", e.PKG, "android.permission.POST_NOTIFICATIONS")
    e.shell("cmd", "notification", "allow_listener", e.NLS)
    e.logcat_clear()
    e.shell("am", "start", "-n", e.SETUP)
    time.sleep(1.5)
    ok = e.tap_text("Start btether service")
    if not ok:
        # Scroll state can vary after a prior Activity instance; retry from a fresh start.
        e.force_stop(e.PKG)
        time.sleep(0.2)
        e.shell("am", "start", "-n", e.SETUP)
        time.sleep(1.5)
        ok = e.tap_text("Start btether service")
    logs = e.wait_for_logcat_contains(["listening on 0.0.0.0:1716", "Blood core ready"], 8.0)
    assert ok and "listening on 0.0.0.0:1716" in logs, logs[-1200:]
    time.sleep(0.5)


def try_connect() -> tuple[bool, str]:
    m = MockMac(port=e.PORT)
    try:
        m.connect()
        try:
            p = m.recv_packet(2.0)
        except Exception as ex:
            return True, f"handshake ok but read error: {ex}"
        return True, f"received {p}"
    except Exception as ex:
        return False, f"{type(ex).__name__}: {ex}"
    finally:
        m.close()


def main() -> int:
    e.adb("forward", f"tcp:{e.PORT}", "tcp:1716")
    correct = mock_fp()
    original = read_prefs()
    check_ok = True

    # Force a known-good pin state first, then verify success.
    good_xml = re.sub(
        r'<string name="mac_fp">[^<]*</string>',
        f'<string name="mac_fp">{correct}</string>',
        original,
    )
    if 'name="mac_fp"' not in good_xml:
        good_xml = good_xml.replace("</map>", f'    <string name="mac_fp">{correct}</string>\n</map>')
    e.adb("forward", f"tcp:{e.PORT}", "tcp:1716")
    write_prefs(good_xml)
    start_service()
    ok_good, detail_good = try_connect()
    e.check(ok_good and "kdeconnect.identity" in detail_good,
            "correct pinned Mac certificate is accepted (identity received)", detail_good)

    # Bogus pin -> TLS must fail closed.
    bogus = ":".join(["00"] * 32)
    bad_xml = re.sub(
        r'<string name="mac_fp">[^<]*</string>',
        f'<string name="mac_fp">{bogus}</string>',
        good_xml,
    )
    write_prefs(bad_xml)
    start_service()
    ok_bad, detail_bad = try_connect()
    e.check(not ok_bad, "mismatching Mac certificate is rejected during TLS handshake", detail_bad)
    logs = e.logcat("btether", "btether-transport")
    e.check("Mac connected" not in logs, "phone never reports a connection with the wrong pin", logs[-1000:])
    e.check("connection ended" in logs or "SSLHandshakeException" in logs,
            "phone logs the rejected TLS handshake", logs[-1500:])

    # Restore the original prefs (same good pin) and verify the service recovers.
    write_prefs(original if f'<string name="mac_fp">{correct}</string>' in original else good_xml)
    start_service()
    ok_again, detail_again = try_connect()
    e.check(ok_again and "kdeconnect.identity" in detail_again,
            "connection succeeds again after fixing the pin", detail_again)

    failed = [m for ok, m in e.results if not ok]
    print(f"\n{len(e.results) - len(failed)}/{len(e.results)} pin checks passed")
    for m in failed:
        print(" -", m)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
