#!/usr/bin/env python3
"""Full mock KDE Connect phone test for btether.

Runs against a daemon started with a temp HOME/config and checks:
identity/capabilities, initial plugin requests, SMS caching/dedupe/send/history,
contacts sync, notifications sync/reply/dismiss, telephony, connectivity, lock,
remote volume, media commands, Mac-as-player, run commands, mousepad ack,
incoming and outgoing file payload transfers over pinned TLS, and SMS attachments.
"""
import json, os, socket, ssl, subprocess, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BT = os.path.join(ROOT, "btether")
TMP = os.environ["BT_MOCK_HOME"]
MOCK_ID = os.environ["MOCK_ID"]
ENV = dict(os.environ, HOME=TMP)
CERT = os.path.join(HERE, "mock_cert.pem")
KEY = os.path.join(HERE, "mock_key.pem")

failures = []

def check(name, cond, detail=""):
    if cond:
        print("PASS", name, flush=True)
    else:
        print("FAIL", name, detail, flush=True)
        failures.append(name)

def cli(*args, timeout=35):
    return subprocess.run([BT, *args], env=ENV, capture_output=True, text=True, timeout=timeout)

def pkt(pid, typ, body):
    return (json.dumps({"id": pid, "type": typ, "body": body}, separators=(",", ":")) + "\n").encode()

class Phone:
    def __init__(self):
        self.sock = socket.create_connection(("127.0.0.1", 1716), timeout=5)
        plain = pkt(1, "kdeconnect.identity", {
            "deviceId": MOCK_ID, "deviceName": "Mock Phone", "deviceType": "phone",
            "protocolVersion": 8,
            "incomingCapabilities": ["kdeconnect.ping", "kdeconnect.share.request"],
            "outgoingCapabilities": ["kdeconnect.ping", "kdeconnect.share.request"]})
        self.sock.sendall(plain)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(CERT, KEY)
        self.tls = ctx.wrap_socket(self.sock, server_side=True)
        self.tls.settimeout(0.2)
        self.buf = b""
        self.received = []
        self.pid = 100
        self.lock = threading.Lock()

    def send(self, typ, body):
        self.pid += 1
        self.tls.sendall(pkt(self.pid, typ, body))

    def pump(self, seconds=0.4):
        end = time.time() + seconds
        out = []
        while time.time() < end:
            try:
                data = self.tls.recv(65536)
            except socket.timeout:
                continue
            except OSError:
                break
            if not data:
                break
            self.buf += data
            while b"\n" in self.buf:
                line, self.buf = self.buf.split(b"\n", 1)
                if line.strip():
                    try:
                        obj = json.loads(line)
                        with self.lock:
                            self.received.append(obj)
                        out.append(obj)
                    except Exception:
                        pass
        return out

    def wait_for(self, pred, timeout=8.0):
        end = time.time() + timeout
        while time.time() < end:
            with self.lock:
                for obj in self.received:
                    if pred(obj):
                        return obj
            self.pump(0.2)
        with self.lock:
            for obj in self.received:
                if pred(obj):
                    return obj
        return None

    def types(self):
        with self.lock:
            return {o.get("type") for o in self.received}

def payload_server(port, data):
    ready = threading.Event()
    box = {}
    def run():
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", port))
        srv.listen(1)
        srv.settimeout(15)
        box["ready"] = True
        ready.set()
        try:
            c, _ = srv.accept()
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(CERT, KEY)
            t = ctx.wrap_socket(c, server_side=True)
            t.sendall(data)
            time.sleep(0.1)
            t.close()
            box["ok"] = True
        except Exception as e:
            box["err"] = repr(e)
        finally:
            srv.close()
    th = threading.Thread(target=run, daemon=True)
    th.start()
    ready.wait(5)
    return box

def wait_file(path, timeout=8.0):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path) and os.path.getsize(path) > 0:
            return True
        time.sleep(0.1)
    return os.path.exists(path) and os.path.getsize(path) > 0

def main():
    p = Phone()
    p.pump(1.5)

    # Identity and initial capability-driven requests
    ident = p.wait_for(lambda o: o.get("type") == "kdeconnect.identity", 1)
    check("identity sent with capabilities", ident is not None and "kdeconnect.share.request" in ident["body"].get("incomingCapabilities", []))
    types = p.types()
    for t in ["kdeconnect.mpris.request", "kdeconnect.sms.request_conversations",
              "kdeconnect.notification.request", "kdeconnect.contacts.request_all_uids_timestamps",
              "kdeconnect.systemvolume.request", "kdeconnect.systemvolume",
              "kdeconnect.runcommand", "kdeconnect.mousepad.keyboardstate"]:
        check("initial request " + t, t in types)
    check("no lock probe when capability not yet known", "kdeconnect.lock.request" not in types)
    p.send("kdeconnect.identity", {"deviceId": MOCK_ID, "deviceName": "Mock Phone", "deviceType": "phone",
                                  "protocolVersion": 8,
                                  "incomingCapabilities": ["kdeconnect.ping", "kdeconnect.lock.request", "kdeconnect.mpris.request"],
                                  "outgoingCapabilities": ["kdeconnect.ping"]})
    time.sleep(0.35); p.pump(0.25)

    # Phone media state: Android requires every non-list MPRIS request to carry the exact player name.
    p.send("kdeconnect.mpris", {"playerList": ["Spotify", "Nothing Widgets"], "supportAlbumArtPayload": True})
    player_q = p.wait_for(lambda o: o.get("type") == "kdeconnect.mpris.request" and o.get("body", {}).get("player") == "Spotify" and o.get("body", {}).get("requestNowPlaying") is True, 5)
    check("mpris player metadata queried per player", player_q is not None)
    p.send("kdeconnect.mpris", {"player": "Spotify", "title": "Mock Song", "artist": "Mock Artist", "album": "Mock Album",
                                "isPlaying": False, "pos": 10000, "length": 120000, "volume": 30,
                                "canPlay": True, "canPause": True, "canGoNext": True, "canGoPrevious": True, "canSeek": True,
                                "albumArtUrl": ""})
    time.sleep(0.3); p.pump(0.2)

    # Mac sink list report has the default sink
    report = p.wait_for(lambda o: o.get("type") == "kdeconnect.systemvolume" and "sinkList" in o.get("body", {}))
    check("mac sink list reported", report is not None and report["body"]["sinkList"][0].get("name") == "default")
    # Mac runcommand config contains our test command
    rc_cfg = p.wait_for(lambda o: o.get("type") == "kdeconnect.runcommand")
    ok_cfg = False
    if rc_cfg:
        try:
            m = json.loads(rc_cfg["body"]["commandList"])
            ok_cfg = "cmd_test_echo" in m and m["cmd_test_echo"]["command"] == "echo hello-from-run"
        except Exception:
            pass
    check("runcommand config contains test command", ok_cfg)

    # Incoming packets / plugin state
    p.send("kdeconnect.battery", {"currentCharge": 77, "isCharging": True})
    p.send("kdeconnect.connectivity_report", {"signalStrengths": {"1": {"networkType": "5G", "signalStrength": 3}}})
    p.send("kdeconnect.lock", {"isLocked": True})
    p.send("kdeconnect.telephony", {"event": "ringing", "phoneNumber": "+911234", "contactName": "Alice Mock"})
    p.send("kdeconnect.telephony", {"event": "ringing", "isCancel": True})
    p.send("kdeconnect.systemvolume", {"sinkList": [{"name": "media", "description": "Phone Speaker", "volume": 7, "maxVolume": 15, "muted": False, "enabled": True}]})
    p.send("kdeconnect.notification", {"id": "n1", "appName": "MockApp", "title": "Hello", "text": "from mock phone", "requestReplyId": "r1", "time": 1700000000000})
    p.send("kdeconnect.notification", {"id": "n2", "appName": "GoneApp", "title": "Bye", "text": "should be cancelled", "time": 1700000000001})
    p.send("kdeconnect.notification", {"id": "n2", "isCancel": True})
    p.send("kdeconnect.notification", {"id": "n3", "appName": "SyncApp", "title": "Old", "text": "silent sync", "silent": True})
    p.send("kdeconnect.notification", {"id": "otp1", "appName": "Messages", "title": "Bank", "text": "Your verification code is 482913. Do not share it.", "time": 1700000000002})
    time.sleep(0.6)
    clip_now = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
    check("OTP auto-copied to Mac clipboard", clip_now == "482913", repr(clip_now))
    p.send("kdeconnect.presenter", {"dx": 0.01, "dy": 0.02})
    p.send("kdeconnect.mousepad.request", {"dx": 0, "dy": 0, "sendAck": True})

    # SMS: one thread, duplicate message must be ignored
    msg1 = {"event": 1, "body": "hello mock sms", "addresses": [{"address": "+911234"}], "date": 1700000001000, "type": 1, "thread_id": 42, "read": True}
    msg2 = {"event": 1, "body": "second mock sms", "addresses": [{"address": "+911234"}], "date": 1700000002000, "type": 2, "thread_id": 42, "read": True}
    p.send("kdeconnect.sms.messages", {"messages": [msg1]})
    p.send("kdeconnect.sms.messages", {"messages": [msg1]})
    p.send("kdeconnect.sms.messages", {"messages": [msg2]})
    p.send("kdeconnect.sms.messages", {"messages": [{"event": 1, "body": "other thread", "addresses": [{"address": "+919999"}], "date": 1700000003000, "type": 1, "thread_id": 43, "read": True}]})

    # Contacts: phone sends uids/timestamps; daemon must request vcards
    p.send("kdeconnect.contacts.response_uids_timestamps", {"uids": ["u1", "u2"], "u1": 111, "u2": 222})
    req = p.wait_for(lambda o: o.get("type") == "kdeconnect.contacts.request_vcards_by_uid", 5)
    check("contacts vcards requested", req is not None and set(req["body"].get("uids", [])) == {"u1", "u2"})
    p.send("kdeconnect.contacts.response_vcards", {"uids": ["u1", "u2"],
        "u1": "BEGIN:VCARD\nFN:Alice Mock\nTEL;TYPE=CELL:+911234\nEND:VCARD",
        "u2": "BEGIN:VCARD\nFN:Bob Mock\nTEL;TYPE=CELL:+919999\nEND:VCARD"})

    # Run command requested by the phone
    p.send("kdeconnect.runcommand.request", {"key": "cmd_test_echo"})
    started = p.wait_for(lambda o: o.get("type") == "kdeconnect.runcommand.output" and o["body"].get("commandStarted"), 5)
    output = p.wait_for(lambda o: o.get("type") == "kdeconnect.runcommand.output" and o["body"].get("commandOutput"), 5)
    finished = p.wait_for(lambda o: o.get("type") == "kdeconnect.runcommand.output" and o["body"].get("commandFinished"), 5)
    check("runcommand started", started is not None and started["body"].get("command") == "echo hello-from-run")
    check("runcommand stdout", output is not None and "hello-from-run" in output["body"].get("stdout", []))
    check("runcommand finished success", finished is not None and finished["body"].get("success") is True and finished["body"].get("exitCode") == 0)

    # Mousepad ack
    ack = p.wait_for(lambda o: o.get("type") == "kdeconnect.mousepad.echo" and o["body"].get("isAck"), 5)
    check("mousepad ack", ack is not None)

    # Mac-as-player / Mac volume requests from phone
    p.send("kdeconnect.mpris.request", {"requestPlayerList": True})
    plist = p.wait_for(lambda o: o.get("type") == "kdeconnect.mpris" and "playerList" in o.get("body", {}), 5)
    check("mac player list", plist is not None and plist["body"]["playerList"] == ["This Mac"])
    p.send("kdeconnect.mpris.request", {"player": "This Mac", "requestNowPlaying": True})
    now = p.wait_for(lambda o: o.get("type") == "kdeconnect.mpris" and o.get("body", {}).get("player") == "This Mac" and "title" in o.get("body", {}), 5)
    check("mac now playing report", now is not None and now["body"].get("title") == "Media on this Mac")
    p.send("kdeconnect.systemvolume.request", {"requestSinks": True})
    time.sleep(0.4); p.pump(0.4)

    # Incoming file via payload side channel (path traversal must be sanitised)
    payload = b"mock file from phone\n" * 100
    box = payload_server(1760, payload)
    p.tls.sendall((json.dumps({"id": 9001, "type": "kdeconnect.share.request", "body": {"filename": "../evil/mock-file.txt", "numberOfFiles": 1, "totalPayloadSize": len(payload)},
                               "payloadSize": len(payload), "payloadTransferInfo": {"port": 1760}}, separators=(",", ":")) + "\n").encode())
    # handle_packet blocks the daemon loop until payload fetch completes
    dest = os.path.join(TMP, "Downloads", "mock-file.txt")
    check("incoming file saved to Downloads", wait_file(dest, 8) and open(dest, "rb").read() == payload)
    time.sleep(0.3); p.pump(0.2)

    # Incoming SMS attachment via payload side channel
    att = b"sms attachment bytes\n"
    box2 = payload_server(1761, att)
    p.tls.sendall((json.dumps({"id": 9002, "type": "kdeconnect.sms.attachment_file", "body": {"filename": "att.txt", "thread_id": 42},
                               "payloadSize": len(att), "payloadTransferInfo": {"port": 1761}}, separators=(",", ":")) + "\n").encode())
    adest = os.path.join(TMP, ".cache", "btether", "attachments", "att.txt")
    check("sms attachment saved", wait_file(adest, 8) and open(adest, "rb").read() == att)
    time.sleep(0.3); p.pump(0.2)

    # Control CLI checks
    st = cli("status").stdout
    check("status reports state", "connected peer=127.0.0.1" in st and "battery=77% charging=true" in st and "signal=5G strength=3/4" in st and "locked=true" in st, st)

    threads = cli("threads").stdout
    check("sms threads cached", "[42]" in threads and "+911234" in threads and "second mock sms" in threads and "[43]" in threads, threads)
    hist = cli("history", "42").stdout
    lines = [l for l in hist.strip().splitlines() if l.strip()]
    check("sms dedupe and history", len(lines) == 2 and "hello mock sms" in hist and "second mock sms" in hist, hist)
    contacts = cli("contacts").stdout
    check("contacts cached", "Alice Mock" in contacts and "+911234" in contacts and "Bob Mock" in contacts, contacts)
    notifs = cli("notifs").stdout
    check("notifications cached and cancelled removed", "MockApp" in notifs and "SyncApp" in notifs and "GoneApp" not in notifs, notifs)

    # Outgoing CLI commands
    r = cli("sms", "+911234", "hello from mac")
    sms_pkt = p.wait_for(lambda o: o.get("type") == "kdeconnect.sms.request" and o["body"].get("messageBody") == "hello from mac", 5)
    check("sms send packet", r.returncode == 0 and sms_pkt is not None and sms_pkt["body"].get("version") == 2 and sms_pkt["body"]["addresses"][0]["address"] == "+911234", r.stdout + r.stderr)

    r = cli("notifreply", "n1", "reply from mac")
    rep = p.wait_for(lambda o: o.get("type") == "kdeconnect.notification.reply", 5)
    check("notification reply packet", r.returncode == 0 and rep is not None and rep["body"].get("requestReplyId") == "r1" and rep["body"].get("message") == "reply from mac", r.stdout + r.stderr)

    r = cli("notifdismiss", "n1")
    can = p.wait_for(lambda o: o.get("type") == "kdeconnect.notification.request" and o["body"].get("cancel") == "n1", 5)
    check("notification dismiss packet", r.returncode == 0 and can is not None, r.stdout + r.stderr)

    r = cli("lock")
    lk = p.wait_for(lambda o: o.get("type") == "kdeconnect.lock.request" and o["body"].get("setLocked") is True, 5)
    check("lock phone packet", lk is not None, r.stdout)

    r = cli("mute")
    mt = p.wait_for(lambda o: o.get("type") == "kdeconnect.telephony.request_mute", 5)
    check("mute ringer packet", mt is not None, r.stdout)

    r = cli("media", "toggle")
    mp = p.wait_for(lambda o: o.get("type") == "kdeconnect.mpris.request" and o["body"].get("action") == "PlayPause" and o["body"].get("player") == "Spotify", 5)
    check("media toggle packet carries player", r.returncode == 0 and mp is not None and mp["body"] == {"action": "PlayPause", "player": "Spotify"}, r.stdout + str(mp))
    for cmd, action in [("play", "Play"), ("pause", "Pause"), ("next", "Next"), ("prev", "Previous")]:
        r = cli("media", cmd)
        ap = p.wait_for(lambda o, a=action: o.get("type") == "kdeconnect.mpris.request" and o["body"].get("action") == a and o["body"].get("player") == "Spotify", 5)
        check("media " + cmd + " packet", ap is not None and ap["body"] == {"action": action, "player": "Spotify"}, r.stdout + str(ap))

    r = cli("playervol", "55")
    pv = p.wait_for(lambda o: o.get("type") == "kdeconnect.mpris.request" and o["body"].get("setVolume") == 55 and o["body"].get("player") == "Spotify", 5)
    check("phone player volume carries player", pv is not None and pv["body"] == {"setVolume": 55, "player": "Spotify"}, r.stdout + str(pv))

    r = cli("seek", "15000")
    sp = p.wait_for(lambda o: o.get("type") == "kdeconnect.mpris.request" and o["body"].get("SetPosition") == 25000 and o["body"].get("player") == "Spotify", 5)
    check("seek sends absolute SetPosition with player", sp is not None and sp["body"] == {"SetPosition": 25000, "player": "Spotify"}, r.stdout + str(sp))

    # Incremental MPRIS update (only isPlaying) must keep title/artist and update state.
    p.send("kdeconnect.mpris", {"player": "Spotify", "isPlaying": True})
    time.sleep(0.4)
    st2 = cli("status").stdout
    check("partial mpris update keeps track and flips playing", "media=Mock Song — Mock Artist (playing)" in st2, st2)

    r = cli("ring")
    fm = p.wait_for(lambda o: o.get("type") == "kdeconnect.findmyphone.request", 5)
    check("ring phone packet", fm is not None, r.stdout)

    r = cli("sftp")
    sf = p.wait_for(lambda o: o.get("type") == "kdeconnect.sftp.request" and o["body"].get("startBrowsing") is True, 5)
    check("sftp request packet", sf is not None, r.stdout)

    # Outgoing file payload: daemon announces, mock connects as TLS client and fetches
    src = os.path.join(TMP, "outgoing-test.bin")
    out_data = b"hello from Mac file share\n" * 50
    open(src, "wb").write(out_data)
    proc = subprocess.Popen([BT, "sendfile", src], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    ann = p.wait_for(lambda o: o.get("type") == "kdeconnect.share.request" and o["body"].get("filename") == "outgoing-test.bin", 8)
    got_out = b""
    if ann:
        port = ann["payloadTransferInfo"]["port"]
        c = socket.create_connection(("127.0.0.1", port), timeout=5)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.load_cert_chain(CERT, KEY)
        tc = ctx.wrap_socket(c, server_hostname="mock")
        while True:
            try:
                chunk = tc.recv(65536)
            except Exception:
                break
            if not chunk:
                break
            got_out += chunk
        tc.close()
    try:
        out, err = proc.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill(); out, err = proc.communicate()
    check("outgoing file transfer", ann is not None and got_out == out_data and proc.returncode == 0, f"rc={proc.returncode} got={len(got_out)} err={out}{err}")

    p.pump(0.5)
    try:
        p.tls.close()
    except Exception:
        pass
    print("\nMOCK FULL:", "PASS" if not failures else f"FAIL ({len(failures)}): {failures}", flush=True)
    return 0 if not failures else 1

if __name__ == "__main__":
    sys.exit(main())
