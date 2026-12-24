#!/usr/bin/env python3
"""Mock KDE Connect phone: connects to btether (TCP initiator = TLS server), speaks newline JSON."""
import json, socket, ssl, sys, time, os

HERE = os.path.dirname(os.path.abspath(__file__))
env = {}
for line in open(os.path.join(HERE, "mock.env")):
    if "=" in line:
        k, v = line.strip().split("=", 1); env[k] = v
DEVICE_ID = env["MOCK_ID"]

def pkt(id, typ, body):
    return (json.dumps({"id": id, "type": typ, "body": body}, separators=(",", ":")) + "\n").encode()

def recv_lines(sock, buf, want=None, timeout=3.0):
    sock.settimeout(timeout)
    end = time.time() + timeout
    lines = []
    while time.time() < end:
        try:
            chunk = sock.recv(65536)
        except socket.timeout:
            break
        if not chunk: break
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            if line.strip():
                lines.append(json.loads(line))
                if want and len(lines) >= want:
                    return lines, buf
    return lines, buf

def main():
    s = socket.create_connection(("127.0.0.1", 1716), timeout=5)
    plain = pkt(1, "kdeconnect.identity", {
        "deviceId": DEVICE_ID, "deviceName": "Mock Phone", "deviceType": "phone",
        "protocolVersion": 8, "incomingCapabilities": ["kdeconnect.ping"],
        "outgoingCapabilities": ["kdeconnect.ping"]})
    s.sendall(plain)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(os.path.join(HERE, "mock_cert.pem"), os.path.join(HERE, "mock_key.pem"))
    tls = ctx.wrap_socket(s, server_side=True)
    print("TLS up:", tls.version(), flush=True)
    buf = b""
    lines, buf = recv_lines(tls, buf, want=1)
    print("from btether:", lines[:1], flush=True)
    # exercise packet handlers
    tls.sendall(pkt(2, "kdeconnect.ping", {"message": "hello from mock phone"}))
    tls.sendall(pkt(3, "kdeconnect.clipboard", {"content": "mock clipboard text"}))
    tls.sendall(pkt(4, "kdeconnect.battery", {"currentCharge": 77, "isCharging": True}))
    tls.sendall(pkt(5, "kdeconnect.notification", {"appName": "MockApp", "title": "Hello", "text": "from mock phone"}))
    tls.sendall(pkt(6, "kdeconnect.share.request", {"text": "shared text"}))
    time.sleep(0.5)
    # expect control plane to deliver a ping from `btether ping`
    lines, buf = recv_lines(tls, buf, want=1, timeout=6.0)
    print("from btether after ctl:", lines[-1:] if lines else "NONE", flush=True)
    ok = bool(lines) and lines[-1].get("type") == "kdeconnect.ping" and lines[-1]["body"].get("message") == "ctl ping works"
    print("MOCK RESULT:", "PASS" if ok else "FAIL", flush=True)
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
