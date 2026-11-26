#!/usr/bin/env python3
# VK (ВКонтакте) notification relay + per-user mirror service — the companion to VKRelay.dylib.
# Same shape as the MAX relay (/opt/mxrelay/mxrelay.py), different wire protocol:
#  - HTTP POST /api/v1/vk-relay/register  (from the injected VKRelay hook): stores a user's VK
#    session token + push tokens + device UDID and (re)starts that user's mirror.
#  - Per user: opens a VK Long-Poll session with the captured app_id 3140623 access token, watches
#    for new incoming messages (LP code 4), and sends our own APNs alert (sender name + text) to
#    that user's device under our per-bundle cert — because the re-signed VK holds no VK push cert,
#    so VK's own background delivery never reaches the device.
# Runs behind nginx (localhost:8801). Push certs live under certs/<bundleId>/.
#
# Validated path (2026-10-17): messages.getLongPollServer(need_pts=1,lp_version=3) -> {server,key,
# ts}; GET https://{server}?act=a_check&key&ts&wait=25&mode=2&version=3 -> {ts,updates:[[code,..]]};
# code 4 = new message [4,msg_id,flags,peer_id,ts,text,{extra},{attachments}] (flags&2 = outgoing).
import base64
import os, json, time, threading, subprocess, random
from urllib.parse import urlencode, urlparse, parse_qs
from urllib.request import Request, urlopen
from urllib.error import HTTPError
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

D = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(D, "users.json")
PUSH_CERT, PUSH_KEY = os.path.join(D, "push-cert.pem"), os.path.join(D, "push-key.pem")
VOIP_CERT, VOIP_KEY = os.path.join(D, "voip-cert.pem"), os.path.join(D, "voip-key.pem")
CERTS_DIR = os.path.join(D, "certs")  # certs/<bundleId>/{push,voip}-{cert,key}.pem; base fallback

VK_API = "https://api.vk.com"
VK_V = "5.207"
PORT = int(os.environ.get("VKRELAY_PORT", "8801"))
REGISTER_PATH = "/api/v1/vk-relay/register"

# ---- Cert-less background notifications (external / instant-cert users) -------------------------
# External-signed VK (app.<reseller>.aNNN bundle) has no APNs cert, so push_alert cannot deliver. For
# such devices the client runs a silent-audio keepalive and polls /pending; here we queue the message
# there instead of pushing APNs. Our-team (com.ruappstore.*) keep the real APNs path.
PENDING_PATH = "/api/v1/vk-relay/pending"
KEEPALIVE_UDIDS = set(x.strip() for x in os.environ.get("VKRELAY_KEEPALIVE_UDIDS", "").split(",") if x.strip())
_pending = {}
_pending_lock = threading.Lock()
_pending_seq = [0]

def keepalive_for(user):
    if not isinstance(user, dict):
        return False
    udid = user.get("udid")
    if udid and udid in KEEPALIVE_UDIDS:
        return True
    bundle = user.get("bundleId") or ""
    return bool(bundle) and not bundle.startswith("com.ruappstore")

def queue_pending(udid, note):
    if not udid:
        return
    with _pending_lock:
        if note.get("id") is None:
            _pending_seq[0] += 1; note["id"] = _pending_seq[0]
        q = _pending.setdefault(udid, [])
        q.append(note)
        if len(q) > 50:
            del q[:-50]

def take_pending(udid):
    with _pending_lock:
        return _pending.pop(udid, [])

# APNs VoIP payloads cap at 5120 bytes; stay under it with headroom so the push is never rejected.
VOIP_MAX_BYTES = 4800

def _backoff_wait(exc, base):
    """Long back-off for accounts whose token is dead (expired / invalid_grant / 1117): polling them
    every few seconds floods VK and can rate-limit the relay IP, starving healthy accounts. They
    restart with a fresh token when the app next registers, so backing off is safe."""
    m = str(exc).lower()
    if "deactivated" in m or "vk 3610:" in m:
        return float(DEACTIVATED_TTL)
    if "authorization failed" in m or "vk 5:" in m:
        return float(AUTH_DEAD_TTL)
    if "expired" in m or "invalid_grant" in m or "1117" in m or "access token" in m:
        return 300.0
    return base


# Subscription gating: reuse the MAX entitlement endpoint (device-UDID keyed, not MAX-specific).
ENT_URL = os.environ.get("VKRELAY_ENTITLEMENT_URL", "https://ruappstore.com/api/v1/mx-relay/entitlement")
ENT_SECRET = os.environ.get("VKRELAY_SECRET", "")
ENT_TTL = int(os.environ.get("VKRELAY_ENTITLEMENT_TTL", "600"))
# Same protection as the MAX relay: if the backend throttles us (429), hold the last verdict for a
# long time, and never issue more than ENT_MAX_PER_MIN entitlement calls per minute across ALL users.
ENT_429_TTL = int(os.environ.get("VKRELAY_ENTITLEMENT_429_TTL", "1800"))
ENT_MAX_PER_MIN = int(os.environ.get("VKRELAY_ENTITLEMENT_MAX_PER_MIN", "20"))
_ent_budget = []
_ent_budget_lock = threading.Lock()
CHECK_INTERVAL = int(os.environ.get("VKRELAY_CHECK_INTERVAL", "300"))
_entitlement_cache = {}  # udid -> (active, checked_at)

_lock = threading.Lock()
_register_lock = threading.Lock()
_mirrors = {}  # userId -> Mirror

# Dead-token parking. VK answers 5 ("User authorization failed: invalid access_token") or 8 ("User is
# deactivated") for accounts whose token is gone; refresh cannot fix those. Every poller of such a
# user used to retry every few seconds, which burnt the relay's CPU and starved healthy users. A
# parked user is skipped until the app registers a different access token.
_auth_dead = {}  # uid -> (access_token, parked_until)
AUTH_DEAD_TTL = int(os.environ.get("VKRELAY_AUTH_DEAD_TTL", "900"))
DEACTIVATED_TTL = int(os.environ.get("VKRELAY_DEACTIVATED_TTL", "3600"))


def park_auth_dead(user, token, code):
    uid = str(user.get("userId") or "")
    if not uid:
        return
    # 3610 = account deactivated, 5 = token revoked: only a new login helps. 1117 = expired: the
    # refresh may still succeed later, so park it no longer than the old 300 s back-off.
    ttl = {3610: DEACTIVATED_TTL, 5: AUTH_DEAD_TTL}.get(code, 300)
    _auth_dead[uid] = (token, time.time() + ttl)


def auth_parked(user):
    v = _auth_dead.get(str(user.get("userId") or ""))
    return bool(v) and v[0] == user.get("accessToken") and time.time() < v[1]


# Registers are acknowledged at once and applied by a worker. The old inline path held a global lock
# across a backend entitlement call, so registers queued behind it and nginx gave up after 15 s.
import queue as _queue  # noqa: E402
_reg_q = _queue.Queue(maxsize=int(os.environ.get("VKRELAY_REG_QUEUE", "2000")))
_bundle_by_uid = {}  # uid -> last applied bundleId, for the immediate keepAlive answer
_diag_seen = {}      # udid -> last time a diag beacon was logged
DIAG_LOG_INTERVAL = int(os.environ.get("VKRELAY_DIAG_LOG_INTERVAL", "3600"))

# App-icon unread badge. The re-signed VK can't drive its own icon badge, so the relay owns it. The
# badge mirrors VK's real UNREAD-CONVERSATIONS count (messages.getConversations filter=unread → count),
# NOT a per-message tally: it rises on a new chat, falls as chats are read, and survives app opens.
# A dedicated BadgeSync thread (per user) owns it entirely — it is NEVER computed or pushed from the
# message delivery path, so a slow/failed badge push can never delay or drop a message. _badge holds
# the last value we told iOS, to skip redundant badge pushes. Keyed by userId (alerts fan out across
# the user's rotating APNs tokens; the user is the stable key).
_badge = {}  # userId -> last badge value pushed
_badge_lock = threading.Lock()
# After an app open the app zeroes its own icon badge locally, and the exact order of that vs our
# re-push is a race we can't win from one push — so for a few seconds after an open BadgeSync re-asserts
# the true count repeatedly (force=True, bypassing the dedup) to overwrite the local zero. uid -> until_ts.
_reassert_until = {}
REASSERT_WINDOW = int(os.environ.get("VKRELAY_BADGE_REASSERT", "7"))

def send_badge(uid, n, bundle, u, force=False):
    """Silently set the app-icon badge to n (a badge-only push shows no banner). Dedup on last value,
    unless force (used right after an app open to overwrite the app's local zero)."""
    uid = str(uid or "")
    if not uid or n is None:
        return
    with _badge_lock:
        if not force and _badge.get(uid) == n:
            return
        _badge[uid] = n
    send_alert_all(uid, bundle, json.dumps({"aps": {"badge": int(n)}}), u)

def mark_badge_reassert(uid):
    """On an app open: drop the dedup value and open a short window during which BadgeSync keeps
    re-asserting the true unread count, so the badge does NOT vanish just because the app opened — it
    stays until the user actually reads the chats."""
    uid = str(uid or "")
    with _badge_lock:
        _badge.pop(uid, None)
    _reassert_until[uid] = time.time() + REASSERT_WINDOW

def wake_badge(uid):
    """Non-blocking: nudge this user's BadgeSync to refresh now (e.g. after a new message / app open).
    Safe to call from the hot path — it only sets an Event, never does I/O."""
    uid = norm_uid(uid)
    for th in list(_mirrors.get(uid, []) or []):
        if isinstance(th, BadgeSync):
            th.wake.set()


# In-chat suppression (#1). When the user reads a chat, VK LongPoll emits code 6 (read incoming) for
# that peer. For a short window after, a new message in that SAME chat is suppressed — the user is
# looking at it. Per-chat + short TTL = self-expiring and scoped to one chat, so it can never get
# stuck suppressing the whole app the way an app-wide foreground flag did. uid -> {pid: (ts, local_id)}.
_last_read = {}
_last_read_lock = threading.Lock()
INCHAT_TTL = int(os.environ.get("VKRELAY_INCHAT_TTL", "3"))
# A read event (code 6) within ACTIVE_WINDOW of a new message means the user is actively viewing that
# chat; for such a chat we hold the push CONFIRM_DELAY and drop it if VK auto-reads the new message
# (read-after). Every other chat still notifies instantly — the delay only touches the active chat.
ACTIVE_WINDOW = float(os.environ.get("VKRELAY_ACTIVE_WINDOW", "45"))
CONFIRM_DELAY = float(os.environ.get("VKRELAY_CONFIRM_DELAY", "2.0"))

def mark_read(uid, peer_id, local_id=0):
    try:
        pid = int(peer_id)
    except (TypeError, ValueError):
        return
    try:
        lid = int(local_id)
    except (TypeError, ValueError):
        lid = 0
    with _last_read_lock:
        d = _last_read.setdefault(str(uid), {})
        prev = d.get(pid)
        d[pid] = (time.time(), max(lid, prev[1] if prev else 0))

def _read_entry(uid, peer_id):
    try:
        pid = int(peer_id)
    except (TypeError, ValueError):
        return None
    with _last_read_lock:
        return _last_read.get(str(uid), {}).get(pid)

def recently_read(uid, peer_id):
    e = _read_entry(uid, peer_id)
    return bool(e and (time.time() - e[0]) < INCHAT_TTL)

def read_within(uid, peer_id, window):
    e = _read_entry(uid, peer_id)
    return bool(e and (time.time() - e[0]) < window)

def read_after(uid, peer_id, since_ts, msg_id):
    """The user read this chat up to >= msg_id at/after the message arrived -> they are viewing it.
    Fail-open (False) when we cannot tell, so a wanted notification is never dropped."""
    e = _read_entry(uid, peer_id)
    if not e:
        return False
    ts, local_id = e
    try:
        mid = int(msg_id)
    except (TypeError, ValueError):
        return False
    return ts >= since_ts - 1.0 and local_id >= mid


# Muted peers (#2). A background refresh (run inside BadgeSync, never the message path) fills this
# set from push_settings; the hot path only does a cheap set membership test. Fail open: if the set
# was never loaded the user still gets every notification.
_muted = {}  # uid -> (frozenset_of_peer_ids, fetched_at)
_muted_lock = threading.Lock()
MUTED_TTL = int(os.environ.get("VKRELAY_MUTED_TTL", "600"))

def muted_set(uid):
    with _muted_lock:
        v = _muted.get(str(uid))
    return v[0] if v else frozenset()

def refresh_muted(user):
    """BACKGROUND ONLY (BadgeSync). Rebuild the user's muted-peer set from messages.getConversations.
    A conversation's push_settings carries disabled_forever (bool) for a permanent mute and
    disabled_until (-1 = forever, or a future unix ts) for a timed one — any of those = muted.
    Self-throttles on MUTED_TTL so it stays off the message path."""
    uid = str(user.get("userId") or "")
    now = time.time()
    with _muted_lock:
        v = _muted.get(uid)
    if v and now - v[1] < MUTED_TTL:
        return
    peers = set()
    try:
        token = ensure_fresh_token(user) or user.get("accessToken")
        offset = 0
        while True:
            r = vk_get("messages.getConversations", token, user=user, count=200, offset=offset)
            items = (r or {}).get("items") or []
            for it in items:
                conv = it.get("conversation") or {}
                ps = conv.get("push_settings") or {}
                du = ps.get("disabled_until")
                if ps.get("disabled_forever") or du == -1 or (isinstance(du, (int, float)) and du > now):
                    pid = (conv.get("peer") or {}).get("id")
                    if pid is not None:
                        peers.add(int(pid))
            if len(items) < 200:
                break
            offset += 200
            if offset >= 400:   # the 400 most recent chats: a muted chat that gets a message is among them
                break
        with _muted_lock:
            # A skewed fetch time spreads the next refresh over +-30% of the TTL.
            _muted[uid] = (frozenset(peers), now + random.uniform(-0.3, 0.3) * MUTED_TTL)
    except Exception:
        # Keep the old set and wait out the TTL instead of retrying on every badge tick.
        with _muted_lock:
            old = _muted.get(uid)
            _muted[uid] = (old[0] if old else frozenset(), now + random.uniform(-0.3, 0.3) * MUTED_TTL)


def certs_for(bundle, voip=False):
    base = os.path.join(CERTS_DIR, bundle or "_")
    cert = os.path.join(base, "voip-cert.pem" if voip else "push-cert.pem")
    key = os.path.join(base, "voip-key.pem" if voip else "push-key.pem")
    if os.path.isfile(cert) and os.path.isfile(key):
        return cert, key
    return (VOIP_CERT, VOIP_KEY) if voip else (PUSH_CERT, PUSH_KEY)


def norm_uid(v):
    # VK wraps the id as {"value": N}; older hook builds posted that dict verbatim. Coerce to a
    # plain string key so one user never maps to two entries across hook versions.
    if isinstance(v, dict):
        v = v.get("value")
    return str(v) if v is not None else ""


def load_state():
    try:
        return json.load(open(STATE))
    except Exception:
        return {}


def save_state(s):
    with _lock:
        tmp = STATE + ".tmp"
        json.dump(s, open(tmp, "w"), ensure_ascii=False)
        os.replace(tmp, STATE)


def _ent_budget_ok():
    now = time.time()
    with _ent_budget_lock:
        while _ent_budget and now - _ent_budget[0] > 60:
            _ent_budget.pop(0)
        if len(_ent_budget) >= ENT_MAX_PER_MIN:
            return False
        _ent_budget.append(now)
        return True


def check_entitlement(udid):
    if not udid:
        return True  # old/shared build without a per-device UDID: leave ungated.
    now = time.time()
    c = _entitlement_cache.get(udid)
    if c and now - c[1] < c[2]:
        return c[0]
    active = c[0] if c else True  # fail open: a backend blip must not kill notifications.
    # Over budget: do not call the backend; serve the last verdict and retry soon.
    if not _ent_budget_ok():
        _entitlement_cache[udid] = (active, now, 30)
        return active


# Bulk refresh: one backend call answers every UDID the relay holds. One-at-a-time checks under
# ENT_MAX_PER_MIN starved: after a restart most users were never asked and kept the fail-open
# default, so lapsed customers got notifications (and calls) for days. A verdict from the bulk call
# lives until the next pass plus slack, so the per-user path is only used for brand-new registers.
ENT_BULK_URL = ENT_URL.rstrip("/") + "s"  # .../mx-relay/entitlement -> .../mx-relay/entitlements
ENT_BULK_TTL = max(ENT_TTL, CHECK_INTERVAL * 3)

def refresh_entitlements(udids):
    import urllib.request as _ur
    udids = sorted({u for u in udids if u})
    if not udids:
        return True
    try:
        req = _ur.Request(ENT_BULK_URL, data=json.dumps({"udids": udids}).encode(),
            headers={"Content-Type": "application/json", "Accept": "application/json", "X-MX-Relay-Secret": ENT_SECRET}, method="POST")
        with _ur.urlopen(req, timeout=30) as r:
            results = json.loads(r.read()).get("results") or {}
    except Exception as e:
        # Keep the last known verdicts (fail open only for users never seen), retry next pass.
        print(f"[entitle] bulk refresh failed: {e}", flush=True)
        return False
    now = time.time(); denied = 0
    for u in udids:
        v = results.get(u)
        if v is None:
            continue
        ok = bool(v.get("active")); denied += (not ok)
        _entitlement_cache[u] = (ok, now, ENT_BULK_TTL)
    print(f"[entitle] bulk refresh: {len(udids)} udids, {denied} not entitled", flush=True)
    return True
    ttl = ENT_TTL
    try:
        req = Request(ENT_URL, data=json.dumps({"udid": udid}).encode(),
                      headers={"Content-Type": "application/json", "X-MX-Relay-Secret": ENT_SECRET},
                      method="POST")
        with urlopen(req, timeout=10) as r:
            res = json.loads(r.read())
        active = bool(res.get("active"))
        if not active:
            print(f"[entitle] {udid} not entitled ({res.get('reason')})", flush=True)
    except HTTPError as e:
        if e.code == 429:
            ttl = ENT_429_TTL  # backend throttled us: hold the last verdict, stop the stampede
        print(f"[entitle] {udid} check failed: {e}", flush=True)
    except Exception as e:
        print(f"[entitle] {udid} check failed: {e}", flush=True)
    _entitlement_cache[udid] = (active, now, ttl)
    return active


# --- VKID token refresh -------------------------------------------------------------------------
# The captured access token (app_id 3140623) expires ~1 day; VK re-mints it only when the user
# reopens the app. The hook also captures the VKID refreshToken + the device_id candidates it can
# read on our build, so we refresh server-side via VKID OAuth2.1 and keep the mirror alive without
# the user touching the app. VKID binds the refresh token to the EXACT device_id used at auth, so we
# try each captured candidate and remember the one that works (user["deviceId"]).
VKID_AUTH_URL = "https://id.vk.com/oauth2/auth"
VKID_CLIENT_ID = os.environ.get("VKRELAY_VKID_CLIENT_ID", "3140623")
# Per-user refresh backoff: VKID answers slow_down under load; three pollers (calls/mirror/notif)
# each hit an expired token every loop, so without this they flood id.vk.com and the rate limit
# never clears. After a failed refresh we refuse further id.vk.com calls for this user until then.
_refresh_next = {}
_refresh_fails = {}       # uid -> consecutive failed refresh rounds
_REFRESH_COOLDOWN = 90    # ordinary failed refresh (e.g. invalid_grant); doubles per failure
_REFRESH_MAX = 3600
_REFRESH_SLOWDOWN = 600   # VKID returned slow_down (rate limited)
import uuid as _uuid  # noqa: E402
CF_EPOCH = 978307200  # CFAbsoluteTime (2001-01-01) -> Unix epoch offset; accessTokenExpiry is CF time.


def token_expired(user, skew=120):
    exp = user.get("accessTokenExpiry")
    try:
        return exp is not None and (CF_EPOCH + float(exp)) <= time.time() + skew
    except (TypeError, ValueError):
        return False


def _device_candidates(user):
    out = []
    for d in [user.get("deviceId")] + list(user.get("deviceIds", []) or []):
        if isinstance(d, str):
            d = d.strip().strip('"').strip()
        if d and d not in out:
            out.append(d)
    return out


def vkid_refresh(user):
    """Exchange the stored refreshToken for a fresh access token. Updates persisted state + the live
    user dict in place; returns the new access token, or None if no candidate device_id works."""
    uid = norm_uid(user.get("userId"))
    if time.time() < _refresh_next.get(uid, 0):
        return None
    rt = user.get("refreshToken")
    cands = _device_candidates(user)
    if not (rt and cands):
        return None
    saw_slowdown = False
    for dev in cands:
        try:
            data = urlencode({"grant_type": "refresh_token", "refresh_token": rt,
                              "client_id": VKID_CLIENT_ID, "device_id": dev,
                              "state": _uuid.uuid4().hex, "scope": ""}).encode()
            req = Request(VKID_AUTH_URL, data=data,
                          headers={"Content-Type": "application/x-www-form-urlencoded"})
            with urlopen(req, timeout=20) as r:
                res = json.loads(r.read().decode("utf-8"))
        except Exception as e:
            print(f"[refresh] {uid} dev={dev[:8]} HTTP err {e}", flush=True)
            continue
        at = res.get("access_token")
        if at:
            with _lock:
                try:
                    st = json.load(open(STATE))
                except Exception:
                    st = {}
                u = st.get(uid, {})
                u["accessToken"] = at
                if res.get("refresh_token"):
                    u["refreshToken"] = res["refresh_token"]
                u["deviceId"] = dev
                if res.get("expires_in"):
                    u["accessTokenExpiry"] = (time.time() - CF_EPOCH) + float(res["expires_in"])
                st[uid] = u
                tmp = STATE + ".tmp"
                json.dump(st, open(tmp, "w"), ensure_ascii=False)
                os.replace(tmp, STATE)
            # mirror the update into the live dict the running threads hold
            user["accessToken"] = at
            if res.get("refresh_token"):
                user["refreshToken"] = res["refresh_token"]
            user["deviceId"] = dev
            if res.get("expires_in"):
                user["accessTokenExpiry"] = (time.time() - CF_EPOCH) + float(res["expires_in"])
            print(f"[refresh] {uid} OK via dev={dev[:8]} rotated={bool(res.get('refresh_token'))}", flush=True)
            _refresh_next.pop(uid, None)
            _refresh_fails.pop(uid, None)
            _auth_dead.pop(uid, None)
            return at
        if res.get("error") == "slow_down" or res.get("error_code") == 429:
            saw_slowdown = True
        print(f"[refresh] {uid} dev={dev[:8]} -> {res.get('error')}: {res.get('error_description')}",
              flush=True)
    fails = _refresh_fails.get(uid, 0) + 1
    _refresh_fails[uid] = fails
    cool = min(_REFRESH_COOLDOWN * (2 ** (fails - 1)), _REFRESH_MAX)
    _refresh_next[uid] = time.time() + max(cool, _REFRESH_SLOWDOWN if saw_slowdown else 0)
    return None


def ensure_fresh_token(user):
    """Proactively refresh when we know the access token has (nearly) expired."""
    if token_expired(user):
        vkid_refresh(user)
    return user.get("accessToken")


def vk_get(method, token, user=None, _retry=True, **params):
    url = f"{VK_API}/method/{method}?" + urlencode({**params, "access_token": token, "v": VK_V})
    with urlopen(Request(url), timeout=40) as r:
        body = json.loads(r.read().decode("utf-8"))
    if "error" in body:
        e = body["error"]
        # Token expired: 1117 ("access_token has expired") or 5 ("User authorization failed").
        if e.get("error_code") in (5, 1117) and user is not None and _retry:
            nt = vkid_refresh(user)
            if nt:
                return vk_get(method, nt, user=user, _retry=False, **params)
        if e.get("error_code") in (5, 1117, 3610) and user is not None:
            park_auth_dead(user, token, e.get("error_code"))
        raise RuntimeError(f"vk {e.get('error_code')}: {e.get('error_msg')}")
    return body.get("response", {})


def recent_apns(u):
    """The device's recent APNs tokens, newest first (deduped, max 3). A re-signed VK rotates its
    APNs token almost every launch and only the token registered under the real signed identity
    receives our topic=<real bundle> alerts; the relay cannot tell which, so alerts go to the last
    few tokens and 410s prune the dead ones. VoIP is unaffected (its token is stable)."""
    toks = list(u.get("apnsTokens") or [])
    t = u.get("apnsToken")
    if t and t not in toks:
        toks.insert(0, t)
    return [x for x in toks if x][:3]


def send_alert_all(uid, bundle, body, u):
    pc, pk = certs_for(bundle)
    # Read the freshest token history from state (the caller's snapshot can lag behind a new register).
    try:
        fresh = load_state().get(str(uid)) or u
    except Exception:
        fresh = u
    toks = recent_apns(fresh) or recent_apns(u)
    for tok in toks:
        apns_curl(uid, pc, pk, bundle, "alert", tok, body)


# Pooled APNs HTTP/2 clients. A per-push `curl` meant a fresh TLS handshake every notification
# (~1-2s), and because the push is synchronous in the Mirror's LongPoll loop that delay compounded
# onto the NEXT message. httpx keeps one HTTP/2 connection per cert open and multiplexes all pushes
# over it, so a push is a request on an already-open socket (~tens of ms). Thread-safe, shared.
try:
    import httpx as _httpx
    _HAVE_HTTPX = True
except Exception:
    _HAVE_HTTPX = False

_apns_lock = threading.Lock()
_apns_clients = {}  # (cert,key) -> httpx.Client

def _apns_client(cert, key):
    k = (cert, key)
    c = _apns_clients.get(k)
    if c is not None:
        return c
    with _apns_lock:
        c = _apns_clients.get(k)
        if c is None:
            c = _httpx.Client(http2=True, cert=(cert, key), timeout=_httpx.Timeout(10.0),
                              limits=_httpx.Limits(max_keepalive_connections=8, max_connections=16,
                                                   keepalive_expiry=600.0))
            _apns_clients[k] = c
        return c

def _drop_apns_client(cert, key):
    with _apns_lock:
        c = _apns_clients.pop((cert, key), None)
    if c is not None:
        try: c.close()
        except Exception: pass

def _apns_send(cert, key, topic, ptype, token, body):
    """Return (status, payload). Pooled httpx first; on a connection error drop the client and fall
    back to a one-off curl so the push is never lost."""
    headers = {"apns-topic": topic, "apns-push-type": ptype, "apns-priority": "10"}
    if ptype == "voip":
        headers["apns-expiration"] = "0"   # a stale VoIP push must not be stored after hang-up
    if _HAVE_HTTPX:
        try:
            r = _apns_client(cert, key).post(f"https://api.push.apple.com/3/device/{token}",
                                             headers=headers, content=body.encode("utf-8"))
            return str(r.status_code), r.text
        except Exception:
            _drop_apns_client(cert, key)   # connection went away (GOAWAY/idle close) -> curl fallback
    expiration = ["-H", "apns-expiration: 0"] if ptype == "voip" else []
    r = subprocess.run(["curl", "-s", "--http2", "--cert", cert, "--key", key,
                        "-H", f"apns-topic: {topic}", "-H", f"apns-push-type: {ptype}",
                        "-H", "apns-priority: 10", *expiration, "-d", body, "-w", "\n%{http_code}",
                        f"https://api.push.apple.com/3/device/{token}"],
                       capture_output=True, text=True, timeout=10)
    out = (r.stdout or "").rsplit("\n", 1)
    return (out[-1].strip() if len(out) == 2 else ""), (out[0] if len(out) == 2 else (r.stdout or ""))

def apns_curl(uid, cert, key, topic, ptype, token, body):
    """One APNs HTTP/2 push over a pooled keep-alive connection (no per-push TLS handshake); prunes a
    dead token on 410/BadDeviceToken. Shared by the message mirror and the notifications poller."""
    try:
        status, payload = _apns_send(cert, key, topic, ptype, token, body)
        if status == "200":
            print(f"[push] {uid} {ptype} topic={topic} -> 200 OK", flush=True)
            return
        reason = ""
        try:
            reason = (json.loads(payload) or {}).get("reason", "")
        except Exception:
            pass
        print(f"[push] {uid} {ptype} topic={topic} HTTP {status} {reason}", flush=True)
        if status == "410" or reason in ("Unregistered", "BadDeviceToken"):
            try:
                st = load_state(); u = st.get(uid)
                if u:
                    field = "voipToken" if ptype == "voip" else "apnsToken"
                    changed = False
                    if field == "apnsToken":
                        toks = [x for x in (u.get("apnsTokens") or []) if x and x != token]
                        if toks != (u.get("apnsTokens") or []):
                            u["apnsTokens"] = toks; changed = True
                        if u.get("apnsToken") == token:
                            u["apnsToken"] = toks[0] if toks else ""; changed = True
                    elif u.get(field):
                        u[field] = ""; changed = True
                    if changed: save_state(st)
                    print(f"[push] {uid} pruned {field} ({reason or status})", flush=True)
            except Exception as e:
                print(f"[push] {uid} prune failed: {e}", flush=True)
    except Exception as e:
        print(f"[push] {uid} failed: {e}", flush=True)


# VK's notifications.get returns pre-rendered, already-localized text per item (the уведомления
# feed: likes, comments, mentions, reposts, friend events, group activity, …) in a light markup —
# '''bold''' and [id123|Name] / [club123|Name] links. We strip the markup and show VK's own text,
# so wording and language always match what the app would display.
import re  # noqa: E402

_VK_LINK = re.compile(r"\[(?:id|club|public)-?\d+\|([^\]]+)\]")
_VK_BOLD = re.compile(r"'''(.*?)'''")


def _clean_vk_text(s):
    if not isinstance(s, str):
        return ""
    s = _VK_LINK.sub(r"\1", s)        # [id123|Anastasia] -> Anastasia
    s = _VK_BOLD.sub(r"\1", s)        # '''bold''' -> bold
    s = s.replace("{date}", "").replace("\xa0", " ")
    return re.sub(r"\s+", " ", s).strip()


# A LongPoll message with no text still has an attachment — VK itself shows a type label
# ("📷 Фотография", "Стикер", …) instead of a blank push. These are the labels VK's own UI uses;
# we key off the attachN_type fields of LongPoll index 7 (and a couple of `extra` markers).
_ATTACH_LABELS = {
    "photo": ("📷", "Фотография"), "sticker": ("", "Стикер"),
    "audio_message": ("🎤", "Голосовое сообщение"), "video": ("📹", "Видеозапись"),
    "doc": ("📄", "Документ"), "audio": ("🎵", "Аудиозапись"), "wall": ("📝", "Запись"),
    "wall_reply": ("💬", "Комментарий"), "link": ("🔗", "Ссылка"), "market": ("🛍", "Товар"),
    "market_album": ("🛍", "Товары"), "poll": ("📊", "Опрос"), "gift": ("🎁", "Подарок"),
    "graffiti": ("🎨", "Граффити"), "story": ("📖", "История"), "podcast": ("🎙", "Подкаст"),
    "money_transfer": ("💸", "Денежный перевод"), "money_request": ("💰", "Запрос денег"),
}


def _attachment_label(attach, extra):
    """VK-style label for a message that carries only attachments (no text). '' if none."""
    if extra.get("fwd"):
        return "💬 Пересланные сообщения"
    if "geo" in attach or extra.get("geo"):
        return "📍 Местоположение"
    types = [v for k, v in attach.items() if k.endswith("_type")]
    if not types:
        return ""
    first = types[0]
    # LongPoll reports voice messages and graffiti as attach1_type=doc + attach1_kind=audiomsg/graffiti.
    if first == "doc":
        kind = attach.get("attach1_kind")
        first = {"audiomsg": "audio_message", "graffiti": "graffiti"}.get(kind, first)
    emoji, label = _ATTACH_LABELS.get(first, ("📎", "Вложение"))
    out = f"{emoji} {label}".strip() if emoji else label
    if len(types) > 1:
        out += f" (+{len(types) - 1})"
    return out


# A unified notification carries its tap target as action={"type":"custom","url":"https://vk.com/
# wall142304362_1116"} (or photo…, a profile, …). Forwarding that url would make VK open its in-app
# m.vk.ru web view; instead we parse the vk.com object link into VK's OWN native push `type`+keys so
# the tap opens the native screen. Anything we can't map natively gets NO data block -> the tap just
# opens the app (never a web view or an error alert).
_VK_OBJ = re.compile(r"vk\.com/(wall|photo|video|club|public|id|album)(-?\d+)_(\d+)")
_VK_PROFILE = re.compile(r"vk\.com/id(\d+)\b")


def notif_tap_data(item, to_id):
    """Native push `data` for a feed notification's tap, or None to just open the app."""
    act = item.get("action") if isinstance(item.get("action"), dict) else {}
    url = act.get("url") or ""
    data = {"to_id": int(to_id)}
    m = _VK_OBJ.search(url)
    if m:
        kind, owner, oid = m.group(1), int(m.group(2)), int(m.group(3))
        if kind == "wall":
            qs = parse_qs(urlparse(url).query)
            cid = (qs.get("reply") or qs.get("comment") or [None])[0]
            if cid and str(cid).isdigit():   # deep-linked to a comment
                data.update({"type": "comment", "owner_id": owner, "post_id": oid,
                             "item_id": oid, "comment_id": int(cid), "reply_id": int(cid)})
            else:
                data.update({"type": "post", "owner_id": owner, "post_id": oid, "item_id": oid})
            return data
        if kind == "photo":
            data.update({"type": "tag_photo", "owner_id": owner, "photo_id": oid, "item_id": oid})
            return data
    # friend events -> open the user's profile
    if (item.get("icon_type") or "").startswith("friend"):
        pm = _VK_PROFILE.search(url)
        if pm:
            data.update({"type": "friend_found", "user_id": int(pm.group(1)),
                         "from_id": int(pm.group(1))})
            return data
    return None  # unmapped (story/video/club/custom): just open the app, no web view


def format_notification(item):
    """(title, body) from a unified notification, or (None, None) to skip feed-section stubs.
    VK renders the уведомление sentence in `header` (likes/reposts/mentions/friend events have ONLY
    a header; comments add the comment body in `text`). Items with neither are feed sections or
    stubs, which we skip. We show the header as the body (optionally with the comment text)."""
    header = _clean_vk_text(item.get("header"))
    text = _clean_vk_text(item.get("text"))
    if header and text:
        body = f"{header}: {text}"
    else:
        body = header or text
    if not body:
        return None, None
    return "ВКонтакте", body


class NotificationsPoller(threading.Thread):
    """Polls notifications.get and pushes each new уведомление. First poll sets a baseline (no flood
    of old items); afterwards only items newer than the last seen date are pushed."""

    INTERVAL = int(os.environ.get("VKRELAY_NOTIF_INTERVAL", "60"))

    def __init__(self, user):
        super().__init__(daemon=True)
        self.user = user
        self.stop = threading.Event()
        self.seen_after = None

    def run(self):
        self.stop.wait(random.uniform(0, self.INTERVAL))  # de-synchronise users after a restart
        while not self.stop.is_set():
            try:
                self.poll()
            except Exception as e:
                print(f"[notif {self.user.get('userId')}] {e}", flush=True)
                self.stop.wait(_backoff_wait(e, self.INTERVAL)); continue
            self.stop.wait(self.INTERVAL)

    def poll(self):
        u = self.user
        token = u["accessToken"]
        bundle = u.get("bundleId", "")
        apns = u.get("apnsToken", "")
        if not (apns and bundle) or not check_entitlement(u.get("udid")) or auth_parked(u):
            return
        token = ensure_fresh_token(u) or token
        resp = vk_get("notifications.get", token, user=u, count=30)
        items = [it for it in resp.get("items", []) if isinstance(it, dict)]
        dates = [it.get("date", 0) for it in items]
        if self.seen_after is None:
            self.seen_after = max(dates) if dates else 0  # baseline — don't push the backlog
            return
        uid = str(u.get("userId"))
        for it in sorted((it for it in items if it.get("date", 0) > self.seen_after), key=lambda x: x.get("date", 0)):
            title, body = format_notification(it)
            if not body:
                continue
            # No aps.badge here: the app-icon badge tracks unread CONVERSATIONS only (BadgeSync owns
            # it). The notifications feed (likes/comments) must not inflate the chat badge.
            aps = {"alert": {"title": title, "body": body}, "sound": "default", "thread-id": "vk-notif"}
            payload = {"aps": aps}
            tap = notif_tap_data(it, uid)       # native tap target (post/photo/comment/profile)
            if tap:
                payload["data"] = tap
            send_alert_all(uid, bundle, json.dumps(payload, ensure_ascii=False), u)
            print(f"[notif] {uid} {it.get('icon_type')}: len={len(body)} -> push", flush=True)
        if dates:
            self.seen_after = max(self.seen_after, max(dates))


class Mirror(threading.Thread):
    def __init__(self, user):
        super().__init__(daemon=True)
        self.user = user
        self.stop = threading.Event()
        self._names = {}  # uid -> (name, avatar)
        self._peers = {}  # peer id -> (type, chat title)

    def name_avatar(self, uid):
        if uid not in self._names:
            try:
                users = vk_get("users.get", self.user["accessToken"], user=self.user,
                               user_ids=uid, fields="photo_100")
                u = users[0] if users else {}
                nm = f"{u.get('first_name', '')} {u.get('last_name', '')}".strip() or "VK"
                self._names[uid] = (nm, u.get("photo_100"))
            except Exception:
                self._names[uid] = ("VK", None)
        return self._names[uid]

    def peer_info(self, peer_id, extra=None):
        # VK user IDs can exceed the historical 2-billion chat offset. Ask VK for the
        # actual peer type instead of classifying every large ID as a group conversation.
        if peer_id not in self._peers:
            try:
                result = vk_get("messages.getConversationsById", self.user["accessToken"],
                                user=self.user, peer_ids=peer_id)
                item = (result.get("items") or [])[0]
                kind = (item.get("peer") or {}).get("type")
                if kind in ("user", "chat", "group"):
                    title = (item.get("chat_settings") or {}).get("title")
                    self._peers[peer_id] = (kind, title)
            except Exception:
                pass  # Retry the lookup on the next message rather than caching a guess.
        if peer_id in self._peers:
            return self._peers[peer_id]
        extra = extra or {}
        return ("chat" if extra.get("from") or extra.get("title") else "user", extra.get("title"))

    def push_alert(self, token, bundle, title, text, avatar, peer_id, msg_id=0, sender_id=0,
                   peer_type="user"):
        # No mutable-content: VK's own NotificationServiceExtension crashes on the re-signed build
        # (its App Group container is not under our prefix — Nestor/NSFileManager), and it adds
        # nothing we need, so we show the alert directly.
        #
        # The native show_message payload shows a generic alert on this VK build. Its URL
        # handler opens vk://vk.com/im?sel=<peer> directly in the native conversation instead.
        # No aps.badge here: the app-icon badge is the real unread-CONVERSATIONS count, owned by the
        # BadgeSync thread. We only nudge it (non-blocking) so it refreshes right after this message
        # instead of waiting for its next poll — the badge push itself never runs on this hot path.
        aps = {"alert": {"title": title, "body": text or "📷"}, "sound": "default",
               "thread-id": f"vk-{peer_id}"}
        payload = {"aps": aps, "data": {"url": f"vk://vk.com/im?sel={int(peer_id)}"}}
        if keepalive_for(self.user):
            queue_pending(self.user.get("udid"), {"id": (int(msg_id) if msg_id else None),
                          "title": title or "ВКонтакте",
                          "body": text or "📷", "peer": str(int(peer_id))})
            wake_badge(self.user.get("userId"))
            return
        send_alert_all(str(self.user.get("userId")), bundle, json.dumps(payload, ensure_ascii=False), self.user)
        wake_badge(self.user.get("userId"))

    def push_call(self, token, bundle, caller, video=False, peer_id=0):
        # Our own VoIP payload (ruas_call), consumed by VKRelay.dylib's PushKit hook, which reports
        # the call to CallKit itself — VK's vendor call-push decoder is bypassed (it crashes on any
        # non-vendor payload). DETECTION of an incoming VK call (which LongPoll code, or a separate
        # channel) is still unconfirmed and must be wired before this is called from the loop.
        payload = {"aps": {"content-available": 1},
                   "ruas_call": {"caller": caller or "VK", "video": bool(video), "peer_id": peer_id}}
        vc, vk = certs_for(bundle, voip=True)
        self._curl(vc, vk, bundle + ".voip", "voip", token, json.dumps(payload, ensure_ascii=False))

    def _curl(self, cert, key, topic, ptype, token, body):
        apns_curl(str(self.user.get("userId")), cert, key, topic, ptype, token, body)

    def run(self):
        while not self.stop.is_set():
            try:
                self._session()
            except Exception as e:
                print(f"[mirror {self.user.get('userId')}] {e}", flush=True)
                self.stop.wait(_backoff_wait(e, 5)); continue
            # A failure is usually a rotated access token; the hook re-POSTs a fresh one on the next
            # app launch/foreground, which restarts this mirror. Back off meanwhile.
            self.stop.wait(5)

    def _session(self):
        u = self.user
        if auth_parked(u):
            self.stop.wait(60); return
        token = u["accessToken"]
        bundle = u.get("bundleId", "")
        apns = u.get("apnsToken", "")
        last_check = 0.0
        entitled = True
        token = ensure_fresh_token(u) or token
        lp = vk_get("messages.getLongPollServer", token, user=u, need_pts=1, lp_version=3)
        server, key, ts = lp["server"], lp["key"], lp["ts"]
        while not self.stop.is_set():
            url = f"https://{server}?" + urlencode(
                {"act": "a_check", "key": key, "ts": ts, "wait": 25, "mode": 2, "version": 3})
            with urlopen(Request(url), timeout=40) as r:
                res = json.loads(r.read().decode("utf-8"))
            if "failed" in res:
                # 1 = ts outdated (use new ts); 2/3 = key expired -> refetch the LP server.
                if res["failed"] == 1 and "ts" in res:
                    ts = res["ts"]; continue
                return
            ts = res.get("ts", ts)
            now = time.time()
            if now - last_check > ENT_TTL:
                entitled = check_entitlement(u.get("udid")); last_check = now
            if not entitled or not (apns and bundle):
                continue
            uid = str(u.get("userId"))
            for upd in res.get("updates", []):
                if not upd:
                    continue
                # Code 6 = the user read incoming messages in a chat (they're viewing it). Record it
                # for in-chat suppression (#1). Cheap in-memory write; format is [6, peer_id, local_id].
                if upd[0] == 6:
                    if len(upd) > 1:
                        mark_read(uid, upd[1], upd[2] if len(upd) > 2 else 0)
                    continue
                if upd[0] != 4:
                    continue
                flags, peer_id = upd[2], upd[3]
                if flags & 2:  # outgoing — the user sent it
                    continue
                # #1 in-chat: the user is actively reading this chat (read event < INCHAT_TTL ago).
                if recently_read(uid, peer_id):
                    continue
                # #2 muted: the user muted this chat/user/group — cheap set lookup, no API call here.
                if int(peer_id) in muted_set(uid):
                    continue
                text = upd[5] if len(upd) > 5 else ""
                extra = upd[6] if len(upd) > 6 and isinstance(upd[6], dict) else {}
                attach = upd[7] if len(upd) > 7 and isinstance(upd[7], dict) else {}

                peer_type, chat_title = self.peer_info(peer_id, extra)

                # Incoming call. VK writes a call-log message when the call ENDS (LongPoll index 7:
                # attach1_type=call, attach1_call_state, attach1_call_duration). A live CallKit ring
                # is not deliverable on a re-signed build (VK's ring is a VoIP push we can't receive),
                # so we notify a MISSED call (duration 0). An answered call needs no notification.
                if any(v == "call" for k, v in attach.items() if k.endswith("_type")):
                    if int(attach.get("attach1_call_duration", "0") or 0) > 0:
                        continue
                    caller = (self.name_avatar(peer_id)[0] if peer_type != "chat"
                              else (chat_title or extra.get("title") or "Беседа"))
                    print(f"[call] {u.get('userId')} missed call from {peer_id} -> push", flush=True)
                    self.push_alert(apns, bundle, caller, "📞 Пропущенный звонок", None, peer_id,
                                    msg_id=upd[1], sender_id=int(extra.get("from", 0) or 0),
                                    peer_type=peer_type)
                    continue

                # No text -> show VK's own attachment label ("📷 Фотография", "Стикер", …).
                if not text:
                    text = _attachment_label(attach, extra)

                sender = 0
                if peer_type == "chat":  # group chat: title + real sender from `extra`
                    title = chat_title or extra.get("title") or "Беседа"
                    sender = int(extra.get("from", 0) or 0)
                    if sender:
                        nm, _ = self.name_avatar(sender)
                        text = f"{nm}: {text}" if text else nm
                    _, avatar = (None, None)
                else:
                    title, avatar = self.name_avatar(peer_id)
                def _emit(_t=title, _x=text, _av=avatar, _p=peer_id, _mid=upd[1],
                          _sid=sender, _pt=peer_type):
                    print(f"[msg] {u.get('userId')} peer={_p} len={len(str(_x))} -> push", flush=True)
                    self.push_alert(apns, bundle, _t, _x, _av, _p,
                                    msg_id=_mid, sender_id=_sid, peer_type=_pt)
                # #1 in-chat (read-after): in an actively-viewed chat VK auto-reads the new message
                # within ~1s. Only for a chat read from recently do we hold the push and drop it if
                # that read lands; every other chat notifies instantly.
                if read_within(uid, peer_id, ACTIVE_WINDOW):
                    def _confirm(emit=_emit, _p=peer_id, _mid=upd[1], _t0=now):
                        time.sleep(CONFIRM_DELAY)
                        if read_after(uid, _p, _t0, _mid):
                            return
                        emit()
                    threading.Thread(target=_confirm, daemon=True).start()
                else:
                    _emit()


def _decode_conv_params(conv):
    """conversation_params is a base64 blob carrying the WebRTC join info (okcdn ws2 url, call id,
    stun/turn, expiry). Decode it to bytes/text so its structure can be read from the relay log —
    needed to RE VK's call-join entry point for the answer->audio handoff. Returns (kind, text)."""
    import base64
    raw = base64.b64decode(conv + "=" * (-len(conv) % 4))
    try:
        return "utf8", raw.decode("utf-8"), len(raw)
    except Exception:
        return "hex", raw[:384].hex(), len(raw)


def _lz4_block(src, size):
    """Decode one LZ4 block (stdlib only). Raises on malformed input."""
    out = bytearray()
    i = 0
    while i < len(src):
        token = src[i]
        i += 1
        lit = token >> 4
        if lit == 15:
            while True:
                x = src[i]
                i += 1
                lit += x
                if x != 255:
                    break
        out += src[i:i + lit]
        i += lit
        if i >= len(src):
            break
        off = src[i] | (src[i + 1] << 8)
        i += 2
        if off == 0 or off > len(out):
            raise ValueError("bad offset")
        n = token & 15
        if n == 15:
            while True:
                x = src[i]
                i += 1
                n += x
                if x != 255:
                    break
        for _ in range(n + 4):
            out.append(out[-off])
    if len(out) != size:
        raise ValueError("bad size")
    return bytes(out)


def _plain_conversation_params(conv):
    """The calls queue delivers conversation_params as "<size>:<base64 LZ4>", while VK's push path hands
    the field straight to its call SDK, which rejects that form ("Conversation params for incoming call
    are invalid"). Return plain JSON text; anything that does not decode is returned unchanged."""
    if not isinstance(conv, str) or ":" not in conv[:12]:
        return conv
    size, _, body = conv.partition(":")
    if not size.isdigit():
        return conv
    try:
        text = _lz4_block(base64.b64decode(body + "=" * (-len(body) % 4)), int(size)).decode("utf-8")
        json.loads(text)
        return text
    except Exception:
        return conv


def vk_push_call(uid, bundle, voip_token, value):
    """Send VK's OWN native VoIP push so VK presents CallKit and joins the real call itself (ring +
    audio), no reimplementation. VKRelay.dylib leaves a `data`-shaped payload for VK's own
    `-[PKPushManager pushRegistry:didReceiveIncomingPush]` to handle.

    EXACT shape VK parses (RE of VKClient 8.183, research/vk-native-push-formats-2026-10-23.md):
      pushRegistry   -> payload["data"]
      AppSessionManager receivedVoipPushPayload -> data["context"] + data["to_id"]
      VKCallsService handleVoIPPushPayload(context) -> +[VKCPushPayload payloadFromDictionary:context]
      payloadFromDictionary reads context["caller_info"], ["call_id"], ["conversation_params"],
        ["answer_from"] (STRING), ["chat_info"], ["p2p_forbidden"], ["payload"]; callerId =
        caller_info["user_id"].
    We used to send these flat under `data` (no `context`), so VK read context=nil -> callerInfo=nil
    -> `[NSSet setWithObjects: callerInfo]` crashed (NSPlaceholderSet nil object). Now wrapped in
    `context` with to_id alongside, and answer_from as a string."""
    ci_full = value.get("caller_info", {}) or {}
    # Keep caller_info SMALL: VK only needs id + name for the CallKit screen, and the VoIP payload is
    # capped at ~5 KB. photo_base is a base64 blob and photo_*/the whole field duplicated used to blow
    # past the cap, so conversation_params (the WebRTC join token VK REQUIRES) was being dropped and
    # every incoming call failed with OVCCallsError 8 "Conversation params ... invalid".
    ci = {k: ci_full[k] for k in ("user_id", "first_name", "last_name", "photo_400") if ci_full.get(k) is not None}
    context = {
        "call_id": value.get("call_id"),
        "caller_info": ci,
        "answer_from": str(value.get("from_id") or value.get("answer_from") or ci_full.get("user_id") or ""),
        "p2p_forbidden": bool(value.get("p2p_forbidden", False)),
    }
    if value.get("payload") is not None:
        context["payload"] = value["payload"]          # "{\"is_video\":false,...}" (JSON string)
    if value.get("chat_info") is not None:
        context["chat_info"] = value["chat_info"]
    conv = value.get("conversation_params")  # raw compressed "NNN:<base64 lz4>" — VK wants this exact form, not decoded
    if conv:
        context["conversation_params"] = conv
    # -[AppSessionManager receivedVoipPushPayload:...] hands ONLY data["context"] to +[VKCPushPayload
    # payloadFromDictionary:]; without it every field is nil and VK throws on [NSSet setWithObject:nil]
    # before it creates a session or reports the call.
    payload = {"data": {"to_id": int(uid), "context": context}}
    # VoIP pushes cap at ~5 KB; conversation_params is the big field. If over, drop it.
    if conv and len(json.dumps(payload, ensure_ascii=False).encode()) > VOIP_MAX_BYTES:
        context.pop("conversation_params", None)
        print(f"[call] {uid} conv_params dropped (payload > {VOIP_MAX_BYTES}B); call_id only", flush=True)
    vc, vk = certs_for(bundle, voip=True)
    apns_curl(uid, vc, vk, bundle + ".voip", "voip", voip_token, json.dumps(payload, ensure_ascii=False))


class CallsPoller(threading.Thread):
    """Subscribes to the user's VK calls queue and, on an incoming call, sends our own VoIP push so
    the re-signed app rings via CallKit even when it is killed/backgrounded (VK's own VoIP push can
    never reach our bundle). Uses the stored mobile access token (client_id 3140623) — no web auth.
    Device-confirmed: with the app KILLED, queue.subscribe(calls_<uid>_3140623_1) + a_check delivers
    `{"data":{"type":"incoming_call","value":{call_id,caller_info,payload:{is_video}}}}` in real time."""

    CLIENT_ID = "3140623"

    def __init__(self, user):
        super().__init__(daemon=True)
        self.user = user
        self.stop = threading.Event()
        self._rung = set()  # call_ids already pushed, so one call rings once

    def _subscribe(self, token, uid, _retry=True):
        qid = "calls_%s_%s_1" % (uid, self.CLIENT_ID)
        url = f"{VK_API}/method/queue.subscribe?" + urlencode(
            {"queue_ids": qid, "access_token": token, "v": VK_V, "client_id": self.CLIENT_ID})
        r = json.loads(urlopen(Request(url), timeout=20).read().decode("utf-8"))
        if "error" in r:
            if r["error"].get("error_code") in (5, 1117) and _retry:   # token expired -> refresh + retry
                nt = vkid_refresh(self.user)
                if nt:
                    return self._subscribe(nt, uid, _retry=False)
            raise RuntimeError("queue.subscribe: " + str(r["error"].get("error_msg")))
        q = r["response"]["queues"][0]
        return r["response"]["base_url"], q["key"], q["timestamp"]

    def run(self):
        while not self.stop.is_set():
            try:
                self._session()
            except Exception as e:
                print(f"[calls {self.user.get('userId')}] {e}", flush=True)
                self.stop.wait(_backoff_wait(e, 4)); continue
            self.stop.wait(4)

    def _session(self):
        u = self.user
        uid = u["userId"]
        token = u["accessToken"]
        bundle = u.get("bundleId", "")
        voip = u.get("voipToken", "")
        if not (voip and bundle):
            return  # calls ring via the VoIP token; nothing to do without it
        if auth_parked(u):
            self.stop.wait(60); return
        token = ensure_fresh_token(u) or token
        base, key, t = self._subscribe(token, uid)
        last_check = 0.0
        entitled = True
        while not self.stop.is_set():
            url = base + "?" + urlencode({"act": "a_check", "key": key, "ts": t, "id": uid, "wait": 25})
            with urlopen(Request(url), timeout=40) as r:
                res = json.loads(r.read().decode("utf-8"))
            if "failed" in res:
                if res["failed"] == 1 and "ts" in res:
                    t = res["ts"]; continue
                base, key, t = self._subscribe(token, uid); continue  # key expired → re-subscribe
            t = res.get("ts", t)
            now = time.time()
            if now - last_check > ENT_TTL:
                entitled = check_entitlement(u.get("udid")); last_check = now
            if not entitled:
                continue
            for ev in res.get("events", []):
                data = ev.get("data", {}) if isinstance(ev, dict) else {}
                if data.get("type") != "incoming_call":
                    continue
                val = data.get("value", {}) or {}
                ci = val.get("caller_info", {}) or {}
                # Skip our OWN outgoing call (the queue echoes it back): the caller is ourselves.
                if str(ci.get("user_id")) == str(uid) or str(val.get("from_id")) == str(uid):
                    continue
                cid = val.get("call_id")
                if cid and cid in self._rung:
                    continue
                if cid:
                    self._rung.add(cid)
                caller = f"{ci.get('first_name', '')} {ci.get('last_name', '')}".strip() or "VK"
                try:
                    video = bool(json.loads(val.get("payload", "{}")).get("is_video"))
                except Exception:
                    video = False
                print(f"[call] {uid} incoming from {caller} (video={video}) -> voip push (ring)",
                      flush=True)
                vk_push_call(str(uid), bundle, voip, value=val)


def _stop(threads):
    for th in (threads or []):
        try:
            th.stop.set()
            if hasattr(th, "wake"):
                th.wake.set()  # wake BadgeSync out of its interval wait so it exits promptly
        except Exception:
            pass


# TEST-ONLY MODE: VK notifications + calls are not in full production yet, so the relay serves ONLY
# these test devices (matched by the device UDID the hook reports). Every other customer gets NO
# mirror — no notifications, no calls — while their re-signed VK still carries the Face-ID-loop fix
# from the dylib. Empty this set to serve everyone (full production rollout).
TEST_ONLY_UDIDS = set()  # 2026-11-15: full rollout to everyone (was 4 test UDIDs; see git bak)


def unread_dialogs(user):
    """Unread-CONVERSATIONS count for the app-icon badge, EXCLUDING muted chats (a muted chat must
    not bump the badge). We fetch the unread conversations and count only those whose peer is not in
    the user's muted set. One cheap API call; only ever called from the BadgeSync thread, never the
    message path."""
    uid = str(user.get("userId") or "")
    try:
        token = ensure_fresh_token(user) or user.get("accessToken")
        muted = muted_set(uid)
        r = vk_get("messages.getConversations", token, user=user, filter="unread",
                   count=(200 if muted else 1))
        if not isinstance(r, dict):
            return None
        items = r.get("items") or []
        n = 0
        for it in items:
            pid = ((it.get("conversation") or {}).get("peer") or {}).get("id")
            if pid is not None and int(pid) in muted:
                continue
            n += 1
        # If the server reports more unread than we fetched (>200, very rare) and none of the first
        # page was muted, fall back to the raw count so we never under-report a large backlog.
        if not muted and isinstance(r.get("count"), int):
            return int(r["count"])
        return n
    except Exception:
        return None


class BadgeSync(threading.Thread):
    """Owns the app-icon unread badge, entirely off the message delivery path. Every INTERVAL (and
    immediately when woken by a new message or an app open) it reads VK's real unread-conversations
    count and silently pushes it: the badge rises on a new chat, falls as chats are read, and is
    re-asserted after the app zeroes it on open. A slow or failed badge push here can never delay a
    message, because messages are pushed by the Mirror thread independently."""

    INTERVAL = int(os.environ.get("VKRELAY_BADGE_INTERVAL", "60"))

    def __init__(self, user):
        super().__init__(daemon=True)
        self.user = user
        self.stop = threading.Event()
        self.wake = threading.Event()

    def run(self):
        self.wake.wait(random.uniform(0, self.INTERVAL))  # de-synchronise users after a restart
        self.wake.clear()
        while not self.stop.is_set():
            reasserting = False
            try:
                u = self.user
                uid = str(u.get("userId"))
                reasserting = _reassert_until.get(uid, 0) > time.time()
                if (u.get("apnsToken") and u.get("bundleId") and not auth_parked(u)
                        and check_entitlement(u.get("udid"))):
                    # Muted-peer set refresh (#2) — background, self-throttled on MUTED_TTL. Kept here
                    # so the message path never makes this API call.
                    refresh_muted(u)
                    if u.get("badge_ok"):
                        n = unread_dialogs(u)
                        if n is not None:
                            # force during the post-open window so the badge survives the app's local
                            # zero and stays visible until the user actually reads the chats.
                            send_badge(uid, n, u.get("bundleId"), u, force=reasserting)
            except Exception as e:
                print(f"[badge {self.user.get('userId')}] {e}", flush=True)
            # Poll fast while re-asserting after an open, otherwise on the interval; wake fires early
            # on a new message / app open.
            self.wake.wait(2 if reasserting else self.INTERVAL)
            self.wake.clear()


def start_or_update(user):
    uid = norm_uid(user.get("userId"))
    if not (uid and user.get("accessToken")):
        return
    if TEST_ONLY_UDIDS and (user.get("udid") or "") not in TEST_ONLY_UDIDS:
        with _lock:
            old = _mirrors.pop(uid, None)
        _stop(old)
        return  # not a test device: no notifications/calls (Face-ID fix still ships in the dylib)
    if not check_entitlement(user.get("udid")):
        with _lock:
            old = _mirrors.pop(uid, None)
        _stop(old)
        print(f"[relay] user {uid} not entitled; mirror off", flush=True)
        return
    with _lock:
        current = _mirrors.get(uid)
        # APNs and PushKit callbacks commonly submit the same registration several times.
        # Restarting healthy workers for each one discards their poll cursors and overlaps
        # in-flight requests. Only replace them when the actual registration has changed.
        comparable = lambda data: {k: v for k, v in data.items() if k != "updatedAt"}
        if (current and all(th.is_alive() and not th.stop.is_set() for th in current)
                and comparable(current[0].user) == comparable(user)):
            return
        _stop(current)
        # messages (real-time LongPoll) + уведомления feed + incoming-call ring (calls queue) +
        # app-icon badge sync (unread-conversations count, off the delivery path)
        threads = [Mirror(user), NotificationsPoller(user), CallsPoller(user), BadgeSync(user)]
        _mirrors[uid] = threads
        for th in threads:
            th.start()


def bundle_has_cert(b):
    return bool(b) and os.path.isdir(os.path.join(CERTS_DIR, b))


def merge_registration(previous, incoming):
    """Keep push tokens during partial registrations from the same installation."""
    merged = dict(incoming)
    same_install = (previous.get("udid") and previous.get("udid") == incoming.get("udid")
                    and previous.get("bundleId") and previous.get("bundleId") == incoming.get("bundleId"))
    if same_install:
        for field in ("apnsToken", "voipToken"):
            if not merged.get(field) and previous.get(field):
                merged[field] = previous[field]
    # Keep a short history of recent APNs tokens (newest first) so alerts can be fanned out across
    # the token the re-signed app rotates through each launch.
    toks = list(previous.get("apnsTokens") or [])
    for t in ([previous.get("apnsToken")] if not same_install else []):
        pass
    newtok = merged.get("apnsToken")
    if newtok:
        toks = [newtok] + [x for x in toks if x and x != newtok]
    merged["apnsTokens"] = toks[:3]
    return merged


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        if self.path.rstrip("/") == PENDING_PATH:
            try:
                n = int(self.headers.get("Content-Length", 0))
                req = json.loads(self.rfile.read(n)) if n else {}
            except Exception:
                self.send_response(400); self.end_headers(); return
            items = take_pending(str(req.get("udid") or ""))
            body = json.dumps({"notifications": items}, ensure_ascii=False).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body); return
        if self.path.rstrip("/") != REGISTER_PATH:
            self.send_response(404); self.end_headers(); return
        try:
            n = int(self.headers.get("Content-Length", 0))
            user = json.loads(self.rfile.read(n))
        except Exception:
            self.send_response(400); self.end_headers(); return
        # Diagnostic beacon from the injected dylib (no userId needed): just log it. Lets us see the
        # dylib's runtime state on device without readable device logs (iOS 27 redacts app os_log).
        if isinstance(user, dict) and user.get("diag"):
            _du = str(user.get("udid"))
            if time.time() - _diag_seen.get(_du, 0) > DIAG_LOG_INTERVAL:
                _diag_seen[_du] = time.time()
                print(f"[diag] {user.get('diag')} udid=...{_du[-6:]} exe={user.get('exe')} build={user.get('build')}", flush=True)
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b'{"ok":true}'); return
        uid = norm_uid(user.get("userId"))
        if not uid:
            self.send_response(422); self.end_headers(); return
        user["userId"] = uid
        incoming_b = user.get("bundleId")
        prev_b = _bundle_by_uid.get(uid)
        ka_b = prev_b if (not bundle_has_cert(incoming_b) and bundle_has_cert(prev_b)) else incoming_b
        try:
            _reg_q.put_nowait(user)
        except _queue.Full:
            print(f"[relay] register queue full, dropped {uid}", flush=True)
        _ka = keepalive_for({**user, "bundleId": ka_b})
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"ok": True, "keepAlive": _ka}).encode())


def apply_register(user):
    uid = user["userId"]
    # A foreground (didBecomeActive) register means the user opened VK: the app zeroes its own icon
    # badge locally. Open a short re-assert window + nudge BadgeSync so it keeps restoring the true
    # unread-conversations count — the badge then stays visible until the user actually reads the
    # chats, instead of vanishing the instant the app opens. Non-blocking.
    if user.get("active"):
        mark_badge_reassert(uid)
        with _muted_lock:                 # force a fresh mute fetch on open so an un-mute applies at once
            _muted.pop(str(uid), None)
        wake_badge(uid)
    # Concurrent APNs and PushKit callbacks can arrive in either order. Serialize the
    # read/update/restart so a partial registration cannot erase the other push token.
    with _register_lock:
        state = load_state()
        user = merge_registration(state.get(uid, {}), user)
        prev_b = state.get(uid, {}).get("bundleId")
        if not bundle_has_cert(user.get("bundleId")) and bundle_has_cert(prev_b):
            print(f"[relay] keep real bundle {prev_b} over {user.get('bundleId')} for {uid}", flush=True)
            user["bundleId"] = prev_b
        # Sticky flag: a register carrying the `active` key proves this device runs the
        # badge-capable dylib, so the relay may drive its icon badge. Old-dylib re-registers lack
        # it, so their badge is never touched (it would otherwise climb with nothing to clear it).
        badge_ok = state.get(uid, {}).get("badge_ok") or ("active" in user)
        state[uid] = {**user, "updatedAt": time.time()}
        if badge_ok:
            state[uid]["badge_ok"] = True
        save_state(state)
        start_or_update(state[uid])
    print(f"[relay] registered user {uid} bundle={user.get('bundleId')} "
          f"apns={str(user.get('apnsToken',''))[:10]} voip={str(user.get('voipToken',''))[:10]}", flush=True)
    _bundle_by_uid[uid] = state[uid].get("bundleId")
    if state[uid].get("accessToken") != (_auth_dead.get(uid) or (None,))[0]:
        _auth_dead.pop(uid, None)       # a new token un-parks the user at once
        _refresh_fails.pop(uid, None)
        _refresh_next.pop(uid, None)


def reg_worker():
    while True:
        user = _reg_q.get()
        try:
            apply_register(user)
        except Exception as e:
            print(f"[register] {user.get('userId')}: {e}", flush=True)
        finally:
            _reg_q.task_done()


def supervisor():
    while True:
        time.sleep(CHECK_INTERVAL)
        _users = load_state()
        refresh_entitlements(u.get("udid") for u in _users.values())
        for uid, user in _users.items():
            try:
                ok = check_entitlement(user.get("udid")); running = uid in _mirrors
                if ok and not running:
                    start_or_update(user)
                elif not ok and running:
                    with _lock:
                        m = _mirrors.pop(uid, None)
                    _stop(m)
                    print(f"[relay] user {uid} subscription lapsed; mirror stopped", flush=True)
            except Exception as e:
                print(f"[supervisor] {uid}: {e}", flush=True)


if __name__ == "__main__":
    for uid, user in load_state().items():
        _bundle_by_uid[uid] = (user or {}).get("bundleId")
    threading.Thread(target=reg_worker, daemon=True).start()
    ThreadingHTTPServer.request_queue_size = 256  # absorb bursts instead of dropping at backlog 5
    ThreadingHTTPServer.daemon_threads = True
    _httpd = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    _http_thread = threading.Thread(target=_httpd.serve_forever, daemon=True)
    _http_thread.start()
    refresh_entitlements(u.get("udid") for u in load_state().values())
    for uid in list(load_state().keys()):
        # Registers are already being applied: restore from the current state under the same lock,
        # so a snapshot taken before a register can never overwrite the newer registration.
        with _register_lock:
            user = load_state().get(uid)
            if user:
                start_or_update(user)
    threading.Thread(target=supervisor, daemon=True).start()
    print(f"[relay] listening on 127.0.0.1:{PORT}, {len(_mirrors)} mirrors restored", flush=True)
    _http_thread.join()  # the HTTP server is the process: exit (systemd restarts) if it ever stops
