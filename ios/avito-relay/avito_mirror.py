#!/usr/bin/env python3
# avito_mirror.py — server-side notification mirror for re-signed Avito (listing 67).
#
# Avito's own push goes Avito-backend -> APNs targeting Avito's own bundle+cert; a re-signed build
# (our bundle com.ruappstore.tgae…) receives nothing. Like the MAX/VK mirrors, THIS process is the
# sender: it polls the user's Avito counters with the user's own session (captured on-device by
# AvitoRelay.dylib) and, when something new arrives, pushes under OUR cert (topic = the signed
# bundle) so the re-signed Avito shows a banner.
#
# Detection (device-reverse-engineered 2026-11-17, api host app.avito.ru, app key in the URL):
#   POST /api/1/messenger/getUnreadCount {}            -> {"success":{"unreadChats":N}}   (messages)
#   GET  /api/2/notifications/count?platform=ios        -> {"success":{"unread":N}}        (the bell)
# Auth is header-based (X-Session JWT + X-DeviceId + X-RemoteDeviceId + anti-fraud f/ft + key param),
# all captured verbatim by the dylib and sent here in the register's "traces". We replay the captured
# header set as-is; it refreshes whenever the app is opened (the dylib re-captures).
#
# Notifications-only, no calls. Gated to TEST_ONLY_UDIDS (dmitriy) until production.
# Runs behind nginx (localhost:8802). Push cert under certs/<bundleId>/push-{cert,key}.pem. Stdlib only.

import json, os, subprocess, time, threading, glob
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

D = os.path.dirname(os.path.abspath(__file__))
CERTS_DIR = os.path.join(D, "certs")
PUSH_CERT = os.path.join(D, "push-cert.pem")
PUSH_KEY = os.path.join(D, "push-key.pem")
STATE = os.path.join(D, "state.json")
CAPTURE_DIR = os.path.join(D, "captures")
PORT = int(os.environ.get("AVITORELAY_PORT", "8802"))
POLL_INTERVAL = int(os.environ.get("AVITORELAY_POLL_INTERVAL", "25"))
API = "https://app.avito.ru"

TEST_ONLY_UDIDS = set(u.strip().upper() for u in os.environ.get(
    "AVITORELAY_TEST_UDIDS", "00008130-00125D492130001C").split(",") if u.strip())
# Force the cert-less (silent-audio keepalive + /pending poll + local notification) path for these
# UDIDs even when the build is signed under our team (com.ruappstore.*) and has no push cert yet —
# used to switch a specific device (Ceyhun) over before its team's push certificate exists.
KEEPALIVE_UDIDS = set(u.strip().upper() for u in os.environ.get(
    "AVITORELAY_KEEPALIVE_UDIDS", "").split(",") if u.strip())

_lock = threading.Lock()

# Cert-less devices (external/instant builds, or forced) get no APNs push; the mirror queues each
# notification here and the on-device dylib polls /pending and raises it as a local notification.
_pending = {}            # udid -> [ {id,title,body}, ... ]
_pending_lock = threading.Lock()
_pending_seq = [0]


def is_certless(u):
    """A device the mirror must reach through /pending instead of APNs: an external/instant build
    (signed under the reseller App ID, not com.ruappstore.*, so no push cert), or one forced by env.
    Our-team builds keep the APNs path untouched."""
    if not isinstance(u, dict):
        return False
    if (u.get("udid") or "").upper() in KEEPALIVE_UDIDS:
        return True
    bundle = u.get("bundleId") or ""
    return bool(bundle) and not bundle.startswith("com.ruappstore")


def accept_register(udid, bundle):
    """Which devices may register: the explicit test device, a forced UDID, or any external/instant
    build (which legitimately carries the dylib, signed under the reseller App ID)."""
    if udid in TEST_ONLY_UDIDS or udid in KEEPALIVE_UDIDS:
        return True
    return bool(bundle) and not bundle.startswith("com.ruappstore")


def queue_pending(udid, note):
    with _pending_lock:
        if "id" not in note or note["id"] is None:
            _pending_seq[0] += 1
            note["id"] = _pending_seq[0]
        q = _pending.setdefault(udid, [])
        q.append(note)
        if len(q) > 50:
            del q[:-50]


def take_pending(udid):
    with _pending_lock:
        return _pending.pop(udid, [])


def load_state():
    try:
        with open(STATE) as f:
            return json.load(f)
    except Exception:
        return {}


def save_state(s):
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f)
    os.replace(tmp, STATE)


def certs_for(bundle):
    base = os.path.join(CERTS_DIR, bundle or "_")
    cert, key = os.path.join(base, "push-cert.pem"), os.path.join(base, "push-key.pem")
    if os.path.isfile(cert) and os.path.isfile(key):
        return cert, key
    return PUSH_CERT, PUSH_KEY


def apns_push(cert, key, topic, token, aps_payload, label=""):
    try:
        body = json.dumps(aps_payload)
        r = subprocess.run(["curl", "-s", "--http2", "--cert", cert, "--key", key,
                            "-H", f"apns-topic: {topic}", "-H", "apns-push-type: alert",
                            "-H", "apns-priority: 10", "-d", body, "-w", "\n%{http_code}",
                            f"https://api.push.apple.com/3/device/{token}"],
                           capture_output=True, text=True, timeout=10)
        out = (r.stdout or "").rsplit("\n", 1)
        status = out[-1].strip() if len(out) == 2 else ""
        reason = ""
        if status != "200":
            try:
                reason = (json.loads(out[0]) or {}).get("reason", "")
            except Exception:
                pass
        print(f"[push] {label} topic={topic} tok={token[:10]}… -> {status} {reason}".rstrip(), flush=True)
        return status, reason
    except Exception as e:
        print(f"[push] {label} failed: {e}", flush=True)
        return "", str(e)


# ---- Avito session, extracted from the dylib's captured requests -------------------------------

# Headers worth replaying (verbatim from the app); the key is carried in the URL query. We drop
# hop-by-hop / per-request-length headers and let curl set them.
_SKIP_HEADERS = {"content-length", "content-type", "host", "connection", "accept-encoding"}
API_KEY = "ZaeC8aidairahqu2Eeb1quee9einaeFieboocohX"


def session_from_traces(traces):
    """Pick the freshest app.avito.ru request and keep its header set + key as the poll session."""
    hdrs = None
    for t in traces or []:
        url = t.get("url") or ""
        if "app.avito.ru/api/" in url and t.get("headers"):
            hdrs = t["headers"]  # last one wins (freshest)
    if not hdrs:
        return None
    key = API_KEY
    # the key the app actually uses, if present in any url
    for t in traces or []:
        u = t.get("url") or ""
        if "key=" in u:
            key = u.split("key=", 1)[1].split("&", 1)[0]
            break
    return {"headers": hdrs, "key": key}


def avito_call(session, method, path, body=None, timeout=12):
    """Replay an API call with the user's captured session headers. Returns (status, json|text)."""
    url = f"{API}{path}{'&' if '?' in path else '?'}key={session['key']}"
    cmd = ["curl", "-s", "-m", str(timeout), "--compressed", "-X", method, url]
    for k, v in (session.get("headers") or {}).items():
        if k.lower() in _SKIP_HEADERS:
            continue
        cmd += ["-H", f"{k}: {v}"]
    if method == "POST":
        cmd += ["-H", "Content-Type: application/json", "-d", body if body is not None else "{}"]
    cmd += ["-w", "\n<<%{http_code}>>"]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 3)
        out = (r.stdout or "").rsplit("\n<<", 1)
        status = out[1].rstrip(">>") if len(out) == 2 else ""
        payload = out[0] if len(out) == 2 else (r.stdout or "")
        try:
            return status, json.loads(payload)
        except Exception:
            return status, payload
    except Exception as e:
        return "", str(e)


def jwt_exp(session):
    """Seconds until the X-Session JWT expires, or None. Used to log/flag staleness early."""
    try:
        import base64
        tok = (session.get("headers") or {}).get("X-Session") or ""
        p = tok.split(".")[1]
        p += "=" * (-len(p) % 4)
        payload = json.loads(base64.urlsafe_b64decode(p))
        return int(payload.get("exp", 0)) - int(time.time())
    except Exception:
        return None


def fetch_channels(session):
    """POST getChannels -> (channels, me_id, stale). channels is a list of chat objects."""
    s, r = avito_call(session, "POST", "/api/1/messenger/getChannels", "{}")
    if s in ("401", "403"):
        return None, None, True
    if s == "200" and isinstance(r, dict):
        chans = (r.get("success") or {}).get("channels") or []
        me = None
        for c in chans:
            me = c.get("userId") or me
        return chans, me, False
    return None, None, False


def fetch_messages(session, channel_id, limit=25):
    """POST getUserVisibleMessages -> list of message objects (newest first), or None."""
    s, r = avito_call(session, "POST", "/api/1/messenger/getUserVisibleMessages",
                      json.dumps({"channelId": channel_id, "limit": limit}))
    if s == "200" and isinstance(r, dict):
        return (r.get("success") or {}).get("messages") or []
    return None


def message_text(lm):
    """Human text for a last-message object (type 1 = text; others get a kind label)."""
    body = lm.get("body") or {}
    t = (body.get("text") or {})
    if isinstance(t, dict) and t.get("text"):
        return t["text"]
    # non-text message kinds
    kinds = {"image": "📷 Фото", "item": "Объявление", "location": "📍 Геопозиция",
             "link": "Ссылка", "call": "Звонок", "file": "Файл", "voice": "Голосовое сообщение"}
    for k, label in kinds.items():
        if k in body:
            return label
    return "Новое сообщение"


def sender_name(chan, author_id):
    # users[] first, then the channel info block; both carry a real name for real conversations
    # (test accounts return the stub "Пользователь не найден" — isStubName=true — so we fall back).
    for u in chan.get("users") or []:
        if u.get("id") == author_id and u.get("name") and not u.get("isStubName"):
            return u["name"]
    info = chan.get("info") or {}
    if info.get("userId") == author_id and info.get("name") and info.get("name") != "Пользователь не найден":
        return info["name"]
    return None


def learn_names(u, chans):
    """Remember each chat's counterpart name, so the live WebSocket path (which only sees ids) can
    title a push with the sender instead of the bare "Авито". Fed by the poller's getChannels."""
    names = dict(u.get("names") or {})          # avito userId -> display name
    chan_name = dict(u.get("chanName") or {})   # channelId -> the other party's name
    for c in chans or []:
        for usr in c.get("users") or []:
            if usr.get("id") and usr.get("name") and not usr.get("isStubName"):
                names[str(usr["id"])] = usr["name"]
        info = c.get("info") or {}
        if info.get("userId") and info.get("name") and info.get("name") != "Пользователь не найден":
            names[str(info["userId"])] = info["name"]
        cn = sender_name(c, (c.get("lastMessage") or {}).get("authorId"))
        if c.get("id") and cn:
            chan_name[c["id"]] = cn
    # bound the maps so they cannot grow without end
    u["names"] = dict(list(names.items())[-500:])
    u["chanName"] = dict(list(chan_name.items())[-500:])


def resolve_sender(udid, from_uid, channel_id):
    """The sender's name for a live WS message. Served from the poller's cache; a chat not polled
    yet is resolved with one getChannels call. Returns None so the caller can fall back to "Авито"."""
    with _lock:
        u = load_state().get(udid) or {}
    names = u.get("names") or {}
    chan_name = u.get("chanName") or {}
    nm = (from_uid and names.get(str(from_uid))) or (channel_id and chan_name.get(channel_id))
    if nm or not u.get("session"):
        return nm or None
    chans, _me, _stale = fetch_channels(u["session"])
    if not chans:
        return None
    with _lock:
        st = load_state()
        uu = st.get(udid)
        if uu is None:
            return None
        learn_names(uu, chans)
        save_state(st)
        names = uu.get("names") or {}
        chan_name = uu.get("chanName") or {}
    return (from_uid and names.get(str(from_uid))) or (channel_id and chan_name.get(channel_id)) or None


# ---- poller -----------------------------------------------------------------------------------

def push_message(udid, u, title, body):
    if len(body) > 150:
        body = body[:149] + "…"
    # Cert-less (external/instant) device: no APNs cert reaches it, so queue the notification for the
    # on-device poll to raise as a local banner, exactly like the MAX/Yaqin relays.
    if is_certless(u):
        queue_pending(udid, {"title": title, "body": body})
        print(f"[pending] {udid} queued {title!r}", flush=True)
        return
    bundle = u.get("bundleId"); apns = u.get("apnsToken")
    if not (bundle and apns):
        return
    cert, key = certs_for(bundle)
    aps = {"aps": {"alert": {"title": title, "body": body}, "sound": "default"}}
    apns_push(cert, key, bundle, apns, aps, label=f"msg {udid}")


def poll_once(udid):
    with _lock:
        st = load_state()
        u = (st.get(udid) or {}).copy()
    session = u.get("session")
    # Need a session to poll Avito. An APNs token is only needed for the push path; cert-less devices
    # deliver through /pending, so they are polled even without one.
    if not session or (not u.get("apnsToken") and not is_certless(u)):
        return
    ttl = jwt_exp(session)
    chans, me, stale = fetch_channels(session)
    if stale:
        print(f"[poll] {udid} session stale (JWT expired, ttl={ttl}) — needs app re-open", flush=True)
        return
    if chans is None:
        return

    # Decide, under lock, which channels changed; then fetch their messages OUTSIDE the lock.
    with _lock:
        st = load_state()
        u = st.get(udid)
        if not u:
            return
        seen = u.get("chats") or {}        # channelId -> {"mid": lastMessage.id, "ts": createdAt}
        first = not u.get("baselineDone")
        changed = []                       # (channel, prev_ts)
        new_seen = dict(seen)
        for c in chans:
            cid = c.get("id")
            lm = c.get("lastMessage") or {}
            mid = lm.get("id")
            ts = lm.get("createdAt") or 0
            if not cid or not mid:
                continue
            author = lm.get("authorId")
            incoming = author and author != me
            prev = seen.get(cid) or {}
            if not first and incoming and prev.get("mid") != mid:
                changed.append((c, prev.get("ts") or 0))
            new_seen[cid] = {"mid": mid, "ts": ts}
        u["chats"] = new_seen
        u["baselineDone"] = True
        u["lastPollAt"] = int(time.time())
        learn_names(u, chans)
        save_state(st)

    # For each changed chat, fetch its messages and push EVERY new inbound one (so a burst of
    # messages that collapsed into one lastMessage between polls is not missed — the 2,4,6 bug).
    pushes = []
    for c, prev_ts in changed:
        cid = c.get("id")
        author_last = (c.get("lastMessage") or {}).get("authorId")
        msgs = fetch_messages(session, cid)
        if msgs is None:
            # fall back to the single lastMessage if the fetch failed
            lm = c.get("lastMessage") or {}
            title = sender_name(c, author_last) or "Авито"
            pushes.append(((lm.get("createdAt") or 0), title, message_text(lm)))
            continue
        for m in msgs:
            if (m.get("authorId") and m.get("authorId") != me
                    and (m.get("createdAt") or 0) > prev_ts):
                title = sender_name(c, m.get("authorId")) or "Авито"
                pushes.append(((m.get("createdAt") or 0), title, message_text(m)))
    # deliver oldest-first, cap a burst
    pushes.sort(key=lambda x: x[0])
    for _, title, body in pushes[:12]:
        push_message(udid, u, title, body)
    if ttl is not None and ttl < 3600:
        print(f"[poll] {udid} session expiring in {ttl}s — re-open Avito to refresh", flush=True)
    print(f"[poll] {udid} channels={len(chans)} new={len(pushes)}", flush=True)


def poller_loop():
    while True:
        try:
            with _lock:
                udids = list(load_state().keys())
            # Every registered device is polled (register is already gated to accepted devices).
            for udid in udids:
                poll_once(udid)
        except Exception as e:
            print(f"[poll] loop error: {e}", flush=True)
        time.sleep(POLL_INTERVAL)


# ---- register ---------------------------------------------------------------------------------

def capture(body):
    try:
        os.makedirs(CAPTURE_DIR, exist_ok=True)
        udid = (body.get("udid") or body.get("idfv") or "noudid")
        fn = os.path.join(CAPTURE_DIR, f"{int(time.time())}-{udid}.json")
        with open(fn, "w") as f:
            json.dump(body, f, ensure_ascii=False)
    except Exception as e:
        print(f"[capture] failed: {e}", flush=True)


def handle_register(body):
    udid = (body.get("udid") or "").strip().upper()
    bundle = body.get("bundleId") or ""
    apns = body.get("apnsToken") or ""
    if not accept_register(udid, bundle):
        print(f"[register] ignored udid={udid or '(none)'} bundle={bundle} (not an accepted device)", flush=True)
        return {"ok": True, "gated": True}

    capture(body)
    session = session_from_traces(body.get("traces"))

    with _lock:
        st = load_state()
        u = st.get(udid) or {}
        u["udid"] = udid
        u["bundleId"] = bundle
        if apns:
            u["apnsToken"] = apns
        if session:
            u["session"] = session           # freshest captured Avito session (refreshes on each open)
        u["updatedAt"] = int(time.time())
        certless = is_certless(u)
        prev_apns = u.get("testPushedFor")
        st[udid] = u
        save_state(st)

    # Cert-less device: no APNs cert, so skip the test push; the on-device poll + local notification
    # is the delivery path. Prove it instead by queueing a one-off "connected" notification once.
    if certless:
        if prev_apns != "certless":
            queue_pending(udid, {"title": "Авито", "body": "Уведомления подключены ✅"})
            with _lock:
                st = load_state()
                if udid in st:
                    st[udid]["testPushedFor"] = "certless"
                    save_state(st)
    # One-off APNs test push to prove the path (once per apns token), our-team devices only.
    elif apns and bundle and prev_apns != apns:
        cert, key = certs_for(bundle)
        aps = {"aps": {"alert": {"title": "Авито", "body": "Уведомления подключены ✅"}, "sound": "default"}}
        status, _ = apns_push(cert, key, bundle, apns, aps, label=f"test {udid}")
        if status == "200":
            with _lock:
                st = load_state()
                if udid in st:
                    st[udid]["testPushedFor"] = apns
                    save_state(st)

    if session:
        restart_ws(udid)          # reconnect the realtime socket with the fresh session
    return {"ok": True, "apns": bool(apns), "bundle": bundle, "session": bool(session), "keepAlive": certless}



# ---- realtime WebSocket mirror (socket.avito.ru) ----------------------------------------------
# Replaces the frequent getChannels poll with ONE persistent WebSocket per user to Avito's messenger
# socket. On a `type:"Message"` server-push we notify instantly. Protocol RE'd on-device (research
# Session 4): RFC-6455 WebSocket + JSON-RPC 2.0; auth via X-Session + X-DeviceId in the handshake,
# no subscribe needed. stdlib only (ssl + manual framing), like the MAX relay. The slow poll stays as
# a safety net only.
import ssl, socket, struct, base64

WS_HOST = "socket.avito.ru"
WS_PATH = ("/?id_version=v3&old_notify=false&app_name=avito_ios&app_version=234.0"
           "&app_version_code=1790926158&use_seq=true")
_ws_mirrors = {}   # udid -> WSMirror


def _ws_client_frame(opcode, data):
    b = bytearray([0x80 | opcode])
    ln = len(data)
    if ln < 126:
        b.append(0x80 | ln)
    elif ln < 65536:
        b.append(0x80 | 126); b += struct.pack(">H", ln)
    else:
        b.append(0x80 | 127); b += struct.pack(">Q", ln)
    mask = os.urandom(4)
    b += mask + bytes(data[i] ^ mask[i % 4] for i in range(ln))
    return bytes(b)


def _ws_parse(buf):
    if len(buf) < 2:
        return None, buf
    b1 = buf[1]; opcode = buf[0] & 0x0f; ln = b1 & 0x7f; i = 2
    if ln == 126:
        if len(buf) < 4: return None, buf
        ln = struct.unpack(">H", buf[2:4])[0]; i = 4
    elif ln == 127:
        if len(buf) < 10: return None, buf
        ln = struct.unpack(">Q", buf[2:10])[0]; i = 10
    mask = None
    if b1 & 0x80:
        if len(buf) < i + 4: return None, buf
        mask = buf[i:i + 4]; i += 4
    if len(buf) < i + ln:
        return None, buf
    p = bytes(buf[i:i + ln])
    if mask:
        p = bytes(p[j] ^ mask[j % 4] for j in range(ln))
    return (opcode, p), buf[i + ln:]


class WSMirror(threading.Thread):
    def __init__(self, udid):
        super().__init__(daemon=True)
        self.udid = udid
        self.stop = threading.Event()

    def run(self):
        while not self.stop.is_set():
            try:
                self._connect_and_listen()
            except Exception as e:
                print(f"[ws {self.udid}] {e}", flush=True)
            self.stop.wait(5)

    def _connect_and_listen(self):
        u = load_state().get(self.udid) or {}
        hdrs = (u.get("session") or {}).get("headers") or {}
        xs = hdrs.get("X-Session"); xd = hdrs.get("X-DeviceId")
        ua = hdrs.get("User-Agent") or "AVITO 234.0 (iPhone16,1; 26.6.1; ru_RU)"
        # A cert-less device has no APNs delivery but still gets instant messages through /pending.
        if not (xs and xd and (u.get("apnsToken") or is_certless(u))):
            self.stop.wait(15); return
        ctx = ssl.create_default_context()
        s = ctx.wrap_socket(socket.create_connection((WS_HOST, 443), timeout=20), server_hostname=WS_HOST)
        try:
            k = base64.b64encode(os.urandom(16)).decode()
            req = ("GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n"
                   "X-Session: %s\r\nX-DeviceId: %s\r\nUser-Agent: %s\r\n"
                   "Origin: https://app.avito.ru\r\n\r\n" % (WS_PATH, WS_HOST, k, xs, xd, ua))
            s.sendall(req.encode())
            buf = b""
            while b"\r\n\r\n" not in buf:
                d = s.recv(4096)
                if not d: raise IOError("handshake closed")
                buf += d
                if len(buf) > 65536: raise IOError("handshake too big")
            if b" 101 " not in buf.split(b"\r\n", 1)[0]:
                raise IOError("no 101: " + buf.split(b"\r\n", 1)[0].decode("latin1"))
            print(f"[ws {self.udid}] connected", flush=True)
            inbuf = bytearray(buf.split(b"\r\n\r\n", 1)[1])
            self_uid = None; last_ping = time.time(); ping_id = 1000; jwt_checked = time.time()
            s.settimeout(1.0)
            while not self.stop.is_set():
                if time.time() - last_ping > 25:
                    s.sendall(_ws_client_frame(0x1, json.dumps(
                        {"id": ping_id, "method": "ping", "jsonrpc": "2.0", "params": []}).encode()))
                    ping_id += 1; last_ping = time.time()
                if time.time() - jwt_checked > 60:
                    jwt_checked = time.time()
                    t = jwt_exp((load_state().get(self.udid) or {}).get("session"))
                    if t is not None and t < 120:
                        print(f"[ws {self.udid}] session near expiry ({t}s), reconnecting", flush=True)
                        return
                try:
                    d = s.recv(16384)
                    if not d: return
                    inbuf += d
                except socket.timeout:
                    continue
                while True:
                    fr, inbuf = _ws_parse(inbuf)
                    if fr is None: break
                    op, pl = fr
                    if op == 0x8: return
                    if op == 0x9:
                        s.sendall(_ws_client_frame(0xA, pl)); continue
                    if op in (0x1, 0x2) and pl:
                        self_uid = self._on_json(pl, self_uid)
        finally:
            try: s.close()
            except Exception: pass

    def _on_json(self, payload, self_uid):
        try:
            m = json.loads(payload)
        except Exception:
            return self_uid
        if m.get("type") == "session":
            uid = (m.get("value") or {}).get("userId")
            return str(uid) if uid is not None else self_uid
        if m.get("type") == "Message" or m.get("type_v2") == "messenger.Message":
            v = m.get("value") or {}
            # OUTGOING (mine) = sender (fromUid) equals the channel-context user (uid); in u2u, uid
            # is always me, and originalUid is ALSO me (context) so it must NOT be used as the sender.
            if v.get("fromUid") and v.get("uid") and v.get("fromUid") == v.get("uid"):
                return self_uid          # the user's own outgoing message
            body = v.get("body") or {}
            text = body.get("text") if isinstance(body.get("text"), str) else None
            if not text:
                text = message_text(v) or "Новое сообщение"
            # Live frames carry ids, not names: resolve the sender from the poller's cache
            # (one-off getChannels for a chat not seen yet), then fall back to "Авито".
            title = (v.get("fromName") or v.get("authorName")
                     or resolve_sender(self.udid, v.get("fromUid"), v.get("channelId")) or "Авито")
            u = load_state().get(self.udid) or {}
            push_message(self.udid, u, title, text)
            print(f"[ws {self.udid}] Message chat={v.get('channelId')} from={title!r} -> push", flush=True)
        return self_uid


def ensure_ws(udid):
    with _lock:
        m = _ws_mirrors.get(udid)
        if m and m.is_alive():
            return
        nm = WSMirror(udid)
        _ws_mirrors[udid] = nm
    nm.start()


def restart_ws(udid):
    with _lock:
        m = _ws_mirrors.pop(udid, None)
    if m:
        m.stop.set()
    ensure_ws(udid)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        path = self.path.rstrip("/")
        try:
            n = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(n) or b"{}")
        except Exception as e:
            return self._send(400, {"ok": False, "error": str(e)})
        if path in ("/pending", "/api/v1/avito-relay/pending"):
            udid = (body.get("udid") or "").strip().upper()
            return self._send(200, {"notifications": take_pending(udid)})
        if path not in ("/register", "/api/v1/avito-relay/register"):
            return self._send(404, {"ok": False})
        try:
            return self._send(200, handle_register(body))
        except Exception as e:
            print(f"[register] error: {e}", flush=True)
            return self._send(500, {"ok": False})

    def do_GET(self):
        if self.path.rstrip("/") == "/health":
            with _lock:
                st = load_state()
            users = {u: {"chats": len(v.get("chats") or {}), "baseline": bool(v.get("baselineDone")),
                         "sessionTtl": jwt_exp(v.get("session")) if v.get("session") else None,
                         "apns": bool(v.get("apnsToken")), "lastPollAt": v.get("lastPollAt")}
                     for u, v in st.items()}
            return self._send(200, {"ok": True, "udids": sorted(TEST_ONLY_UDIDS), "users": users})
        return self._send(404, {"ok": False})


def main():
    print(f"[avito-mirror] listening 127.0.0.1:{PORT}, poll={POLL_INTERVAL}s, udids={sorted(TEST_ONLY_UDIDS)}", flush=True)
    threading.Thread(target=poller_loop, daemon=True).start()
    for _udid in list(load_state().keys()):
        ensure_ws(_udid)
    ThreadingHTTPServer.request_queue_size = 256  # absorb bursts instead of dropping at backlog 5
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
