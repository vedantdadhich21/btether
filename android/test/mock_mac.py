"""Mock KDE Connect v8 peer (Mac side) for btether Android integration tests.

Speaks the same wire shape as btether's Mac daemon:

  TCP connect -> plaintext kdeconnect.identity line -> TLS server handshake
  (client certificate required) -> Newline-delimited JSON packets.

The mock requests a client certificate and records its SHA-256 fingerprint, so an Android
client using AndroidKeyStore for TLS signing is actually exercised.

Run directly for a quick smoke test (connect to adb-forwarded 127.0.0.1:1716):

    python3 test/mock_mac.py --seconds 6
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import select
import socket
import sys
import threading
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID
from OpenSSL import SSL


class TlsConn:
    """Thin blocking adapter over pyOpenSSL's Connection (needed for a custom client-cert accept)."""

    def __init__(self, conn: SSL.Connection, raw: socket.socket) -> None:
        self.conn = conn
        self.raw = raw
        self.timeout: float | None = None

    def settimeout(self, timeout: float | None) -> None:
        self.timeout = timeout

    def gettimeout(self) -> float | None:
        return self.timeout

    def recv(self, n: int) -> bytes:
        deadline = None if self.timeout is None else time.monotonic() + self.timeout

        def wait(read: bool) -> None:
            rem = None if deadline is None else max(0.0, deadline - time.monotonic())
            if rem is not None and rem <= 0:
                raise socket.timeout("TLS read timeout")
            rr, ww, _ = select.select([self.raw] if read else [], [] if read else [self.raw], [], rem)
            if not rr and not ww:
                raise socket.timeout("TLS read timeout")

        while True:
            try:
                return self.conn.recv(n)
            except SSL.WantReadError:
                wait(True)
            except SSL.WantWriteError:
                wait(False)
            except SSL.ZeroReturnError:
                return b""

    def sendall(self, data: bytes) -> None:
        view = memoryview(data)
        deadline = time.monotonic() + 15.0
        while view:
            try:
                sent = self.conn.send(view)
                view = view[sent:]
            except SSL.WantReadError:
                rem = max(0.0, deadline - time.monotonic())
                if rem <= 0 or not select.select([self.raw], [], [], rem)[0]:
                    raise socket.timeout("TLS write timeout")
            except SSL.WantWriteError:
                rem = max(0.0, deadline - time.monotonic())
                if rem <= 0 or not select.select([], [self.raw], [], rem)[1]:
                    raise socket.timeout("TLS write timeout")

    def close(self) -> None:
        try:
            self.conn.shutdown()
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass
        try:
            self.raw.close()
        except Exception:
            pass


DEFAULT_MAC_ID = "0123456789abcdef0123456789abcdef"

MAC_INCOMING = [
    "kdeconnect.ping",
    "kdeconnect.clipboard",
    "kdeconnect.clipboard.connect",
    "kdeconnect.notification",
    "kdeconnect.notification.request",
    "kdeconnect.notification.reply",
    "kdeconnect.battery",
    "kdeconnect.findmyphone.request",
    "kdeconnect.mpris",
    "kdeconnect.mpris.request",
]
MAC_OUTGOING = [
    "kdeconnect.ping",
    "kdeconnect.clipboard",
    "kdeconnect.clipboard.connect",
    "kdeconnect.notification",
    "kdeconnect.notification.request",
    "kdeconnect.notification.reply",
    "kdeconnect.findmyphone.request",
    "kdeconnect.mpris",
    "kdeconnect.mpris.request",
]


def sha256_colon(der: bytes) -> str:
    import hashlib

    d = hashlib.sha256(der).digest()
    return ":".join(f"{b:02x}" for b in d)


def ensure_cert(cert_path: Path, key_path: Path) -> None:
    if cert_path.exists() and key_path.exists():
        return
    key = ec.generate_private_key(ec.SECP256R1())
    subject = issuer = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "mock-mac-btether")])
    now = datetime.now(timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(days=1))
        .not_valid_after(now + timedelta(days=3650))
        .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
        .sign(key, hashes.SHA256())
    )
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    key_path.write_bytes(
        key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
    )


class MockMac:
    def __init__(
        self,
        host: str = "127.0.0.1",
        port: int = 1716,
        certhome: Path | None = None,
        device_id: str = DEFAULT_MAC_ID,
        name: str = "Mock Mac",
        timeout: float = 8.0,
    ) -> None:
        self.host = host
        self.port = port
        self.device_id = device_id
        self.name = name
        self.timeout = timeout
        self.home = certhome or Path(__file__).resolve().parent / ".mock-mac"
        self.home.mkdir(parents=True, exist_ok=True)
        self.cert_path = self.home / "cert.pem"
        self.key_path = self.home / "key.pem"
        ensure_cert(self.cert_path, self.key_path)
        self.phone_fingerprint = ""
        self.phone_cert_subject = ""
        self.raw = None
        self.tls = None
        self._buf = b""
        self._next_id = 100
        self._send_lock = threading.Lock()

    # -- handshake -----------------------------------------------------------------

    def connect(self) -> None:
        raw = socket.create_connection((self.host, self.port), timeout=self.timeout)
        raw.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        ident = {
            "id": self.device_id,
            "type": "kdeconnect.identity",
            "body": {
                "deviceId": self.device_id,
                "deviceName": self.name,
                "deviceType": "laptop",
                "protocolVersion": 8,
                "incomingCapabilities": MAC_INCOMING,
                "outgoingCapabilities": MAC_OUTGOING,
            },
        }
        raw.sendall(json.dumps(ident, separators=(",", ":")).encode() + b"\n")
        raw.settimeout(None)  # pyOpenSSL needs non-blocking I/O; TlsConn/this loop use select
        raw.setblocking(False)
        ctx = SSL.Context(SSL.TLS_SERVER_METHOD)
        ctx.use_certificate_file(str(self.cert_path))
        ctx.use_privatekey_file(str(self.key_path))
        # Like the Mac daemon's SSLSetClientSideAuthenticate(kAlwaysAuthenticate), require a
        # client cert but accept the self-signed KDE-style identity; we pin its fingerprint.
        state = {"depth0": 0}

        def verify_cb(_conn, cert, _errno, depth, _ok):
            if depth == 0:
                state["depth0"] += 1
                if cert is not None:
                    der = cert.to_cryptography().public_bytes(serialization.Encoding.DER)
                    self.phone_fingerprint = sha256_colon(der)
                    self.phone_cert_subject = cert.get_subject().CN or "?"
            return True

        ctx.set_verify(SSL.VERIFY_PEER | SSL.VERIFY_FAIL_IF_NO_PEER_CERT, verify_cb)
        conn = SSL.Connection(ctx, raw)
        conn.set_accept_state()
        deadline = time.monotonic() + self.timeout
        while True:
            try:
                conn.do_handshake()
                break
            except (SSL.WantReadError, SSL.WantWriteError) as e:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raw.close()
                    raise TimeoutError("TLS handshake timed out") from e
                if isinstance(e, SSL.WantReadError):
                    select.select([raw], [], [], rem)
                else:
                    select.select([], [raw], [], rem)
            except Exception:
                raw.close()
                raise
        if state["depth0"] == 0:
            try:
                conn.shutdown()
            except Exception:
                pass
            raw.close()
            raise RuntimeError("TLS client did not present a certificate")
        self.tls = TlsConn(conn, raw)
        self.tls.settimeout(None)
        self.raw = raw

    def send_identity(self) -> None:
        ident = {
            "id": self.device_id,
            "type": "kdeconnect.identity",
            "body": {
                "deviceId": self.device_id,
                "deviceName": self.name,
                "deviceType": "laptop",
                "protocolVersion": 8,
                "incomingCapabilities": MAC_INCOMING,
                "outgoingCapabilities": MAC_OUTGOING,
            },
        }
        self.send(ident)

    def send_raw_line(self, line: str) -> None:
        with self._send_lock:
            self.tls.sendall(line.encode("utf-8") + b"\n")

    def send(self, packet: dict) -> None:
        self.send_raw_line(json.dumps(packet, separators=(",", ":"), ensure_ascii=False))

    def send_packet(self, kind: str, body: dict) -> None:
        self._next_id += 1
        self.send({"id": self._next_id, "type": kind, "body": body})

    def recv_raw_line(self, timeout: float = 5.0) -> str | None:
        """Returns the next newline-delimited line, or None on timeout/EOF."""
        old_timeout = self.tls.gettimeout()
        deadline = time.monotonic() + timeout
        try:
            while b"\n" not in self._buf:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                self.tls.settimeout(remaining)
                try:
                    chunk = self.tls.recv(65536)
                except (socket.timeout, TimeoutError):
                    return None
                if not chunk:
                    return None
                self._buf += chunk
            line, self._buf = self._buf.split(b"\n", 1)
            return line.decode("utf-8", "replace")
        finally:
            try:
                self.tls.settimeout(old_timeout)
            except Exception:
                pass

    def recv_packet(self, timeout: float = 5.0) -> dict | None:
        line = self.recv_raw_line(timeout)
        if line is None:
            return None
        return json.loads(line)

    def drain(self, seconds: float, until=None):
        """Collects packets for up to `seconds`, stopping early once `until(packet)` is true."""
        out = []
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            pkt = self.recv_packet(max(0.05, deadline - time.monotonic()))
            if pkt is None:
                continue
            out.append(pkt)
            if until is not None and until(pkt):
                break
        return out

    def wait_until(self, pred, seconds: float = 5.0):
        deadline = time.monotonic() + seconds
        seen = []
        while time.monotonic() < deadline:
            pkt = self.recv_packet(max(0.05, deadline - time.monotonic()))
            if pkt is None:
                continue
            seen.append(pkt)
            if pred(pkt):
                return pkt, seen
        return None, seen

    def connect_burst(self) -> None:
        self.send_identity()
        self.send_packet(
            "kdeconnect.mpris.request",
            {"requestPlayerList": True, "requestNowPlaying": True, "requestVolume": True},
        )
        self.send_packet("kdeconnect.notification.request", {"request": True})

    def close(self) -> None:
        try:
            if self.tls is not None:
                self.tls.close()
        except Exception:
            pass
        try:
            if self.raw is not None:
                self.raw.close()
        except Exception:
            pass
        self.tls = None
        self.raw = None


def smoke(args) -> int:
    m = MockMac(host=args.host, port=args.port)
    print(f"connecting {args.host}:{args.port} ...", flush=True)
    m.connect()
    print(
        f"TLS OK phone_cert_sha256={m.phone_fingerprint} subject={m.phone_cert_subject}",
        flush=True,
    )
    m.connect_burst()
    deadline = time.monotonic() + args.seconds
    while time.monotonic() < deadline:
        pkt = m.recv_packet(min(1.0, max(0.05, deadline - time.monotonic())))
        if pkt is None:
            continue
        print(json.dumps(pkt, ensure_ascii=False), flush=True)
    m.close()
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=1716)
    ap.add_argument("--seconds", type=float, default=6.0)
    args = ap.parse_args()
    return smoke(args)


if __name__ == "__main__":
    sys.exit(main())
