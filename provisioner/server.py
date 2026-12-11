#!/usr/bin/env python3
"""
NexVault - per-visitor account provisioner
=====================================================

The portal is static HTML.  This tiny service is the only dynamic part: when a
visitor presses "Get my account", it creates a brand-new Nextcloud user with a
unique short username and a unique 4-digit PIN, seeds one private folder, and
(optionally) creates the matching Jellyfin user so the same login works on both.

Guarantees
----------
* usernames are unique (SQLite UNIQUE + collision retry)
* PINs are unique (SQLite UNIQUE + collision retry)
* one account per browser: a long-lived HttpOnly cookie returns the same account
* accounts are ordinary Nextcloud users -> Nextcloud itself isolates their files
* no credentials are written to logs

Configuration (environment)
---------------------------
  NEXTCLOUD_URL, NEXTCLOUD_ADMIN_USER, NEXTCLOUD_ADMIN_PASSWORD
  JELLYFIN_URL, JELLYFIN_ADMIN_USER, JELLYFIN_ADMIN_PASSWORD   (optional)
  DATA_DIR (default /data), PORT (default 9099)
  MAX_ACCOUNTS (default 200)

Only the admin credentials are held here, never sent to the browser.
"""

import base64
import fcntl
import hashlib
import http.cookiejar
import http.cookies
import json
import logging
import os
import re
import secrets
import shutil
import sqlite3
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NC_URL = os.environ.get("NEXTCLOUD_URL", "http://nextcloud").rstrip("/")
NC_USER = os.environ.get("NEXTCLOUD_ADMIN_USER", "")
NC_PASS = os.environ.get("NEXTCLOUD_ADMIN_PASSWORD", "")

JF_URL = os.environ.get("JELLYFIN_URL", "http://jellyfin:8096").rstrip("/")
JF_USER = os.environ.get("JELLYFIN_ADMIN_USER", "")
JF_PASS = os.environ.get("JELLYFIN_ADMIN_PASSWORD", "")

DATA_DIR = os.environ.get("DATA_DIR", "/data")
DB_PATH = os.path.join(DATA_DIR, "guests.db")
PORT = int(os.environ.get("PORT", "9099"))
MAX_ACCOUNTS = int(os.environ.get("MAX_ACCOUNTS", "200"))
POOL_TARGET = int(os.environ.get("POOL_TARGET", "10"))
POOL_REFRESH_SECONDS = float(os.environ.get("POOL_REFRESH_SECONDS", "20"))
LEASES_PATH = os.environ.get("LEASES_PATH", "/data/leases/dnsmasq.leases")
NC_PUBLIC_PORT = os.environ.get("NEXTCLOUD_PUBLIC_PORT", "8080")
PORTAL_PUBLIC_PORT = os.environ.get("PORTAL_PUBLIC_PORT", "8088")
STORAGE_PATH = os.environ.get("STORAGE_PATH", "/data/disk")

RATE_MIN_SECONDS = 10          # one creation per IP per 10 s
RATE_MAX_PER_HOUR = 20         # hard ceiling per IP
COOKIE_NAME = "ad_guest"
COOKIE_MAX_AGE = 60 * 60 * 24 * 365

# Avoid look-alike characters: someone will read this off a projector.
# Memorable, phone-friendly names (word + number). Uniqueness is still enforced
# by the DB + live checks, so names never repeat.
WORDS = (
    "apple", "bamboo", "berry", "breeze", "cedar", "cloud", "coral", "daisy",
    "delta", "dune", "ember", "falcon", "fern", "fjord", "flame", "forest",
    "grove", "harbor", "hazel", "iris", "jade", "lemon", "lotus", "mango",
    "maple", "marble", "meadow", "moon", "nova", "ocean", "olive", "orbit",
    "pebble", "pearl", "panda", "petal", "river", "robin", "sage", "solar",
    "spark", "stone", "sunny", "terra", "tiger", "tulip", "violet", "willow",
    "zenith", "zinnia",
)

CREATE_LOCK = threading.Lock()
ASSIGN_LOCK = threading.Lock()
POOL_FILL_LOCK = threading.Lock()
JF_TOKEN_LOCK = threading.Lock()
JF_TOKEN = {"value": "", "at": 0.0}
LEASE_LOCK = threading.Lock()
LEASE_CACHE = {"at": 0.0, "data": {}}

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s",
)
log = logging.getLogger("provisioner")


# --------------------------------------------------------------------------- db
def db():
    os.makedirs(DATA_DIR, exist_ok=True)
    con = sqlite3.connect(DB_PATH, timeout=15)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA busy_timeout=15000")
    return con


ACCOUNT_COLS = "token, username, pin, display, jf_id, created, ip, mac, status, user_agent"


def init_db():
    with db() as con:
        con.executescript(
            """
            CREATE TABLE IF NOT EXISTS accounts (
                token      TEXT PRIMARY KEY,
                username   TEXT UNIQUE NOT NULL,
                pin        TEXT UNIQUE NOT NULL,
                display    TEXT NOT NULL,
                jf_id      TEXT,
                created    TEXT NOT NULL,
                ip         TEXT NOT NULL DEFAULT '',
                mac        TEXT NOT NULL DEFAULT '',
                status     TEXT NOT NULL DEFAULT 'assigned',
                user_agent TEXT
            );
            CREATE TABLE IF NOT EXISTS rate (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ip TEXT NOT NULL,
                ts REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS rate_ip_ts ON rate(ip, ts);
            """
        )
        # Migrate databases created before visitor identity and the ready pool.
        cols = {r["name"] for r in con.execute("PRAGMA table_info(accounts)")}
        if "mac" not in cols:
            con.execute("ALTER TABLE accounts ADD COLUMN mac TEXT NOT NULL DEFAULT ''")
        if "status" not in cols:
            con.execute("ALTER TABLE accounts ADD COLUMN status TEXT NOT NULL DEFAULT 'assigned'")
        con.execute("UPDATE accounts SET ip = '' WHERE ip IS NULL")
        con.execute("UPDATE accounts SET mac = '' WHERE mac IS NULL")
        con.execute("UPDATE accounts SET status = 'assigned' WHERE status IS NULL")
        con.execute("CREATE INDEX IF NOT EXISTS accounts_mac ON accounts(mac)")
        con.execute("CREATE INDEX IF NOT EXISTS accounts_ip ON accounts(ip)")
        con.execute("CREATE INDEX IF NOT EXISTS accounts_status ON accounts(status)")


def row_for_token(token):
    if not token:
        return None
    with db() as con:
        return con.execute(
            f"SELECT {ACCOUNT_COLS} FROM accounts WHERE token = ? AND status = 'assigned'",
            (token,),
        ).fetchone()


def row_for_mac(mac):
    if not mac:
        return None
    with db() as con:
        return con.execute(
            f"SELECT {ACCOUNT_COLS} FROM accounts WHERE mac = ? AND status = 'assigned'"
            " ORDER BY created DESC LIMIT 1",
            (mac,),
        ).fetchone()


def row_for_ip(ip):
    if not ip:
        return None
    with db() as con:
        return con.execute(
            f"SELECT {ACCOUNT_COLS} FROM accounts WHERE ip = ? AND status = 'assigned'"
            " ORDER BY created DESC LIMIT 1",
            (ip,),
        ).fetchone()


def find_visitor(token, ip, mac):
    """Cookie first; then the DHCP MAC; IP only when the MAC is unknown.

    The MAC is deliberately checked before the IP. If a DHCP lease has been
    reused by a new phone, the new MAC must get a new account - falling back to
    the old IP would hand one visitor another visitor's files.
    """
    row = row_for_token(token)
    if row:
        return row
    if mac:
        return row_for_mac(mac)
    return row_for_ip(ip)


def touch_account(token, ip, mac, user_agent):
    if not token:
        return
    with db() as con:
        con.execute(
            "UPDATE accounts SET"
            " ip = COALESCE(NULLIF(?, ''), ip),"
            " mac = COALESCE(NULLIF(?, ''), mac),"
            " user_agent = COALESCE(NULLIF(?, ''), user_agent)"
            " WHERE token = ? AND status = 'assigned'",
            ((ip or "")[:64], (mac or "")[:32], (user_agent or "")[:200], token),
        )


def username_taken(username):
    with db() as con:
        return con.execute(
            "SELECT 1 FROM accounts WHERE username = ?", (username,)
        ).fetchone() is not None


def pin_taken(pin):
    with db() as con:
        return con.execute(
            "SELECT 1 FROM accounts WHERE pin = ?", (pin,)
        ).fetchone() is not None


def account_count():
    with db() as con:
        return con.execute("SELECT COUNT(*) AS n FROM accounts").fetchone()["n"]


def ready_count():
    with db() as con:
        return con.execute(
            "SELECT COUNT(*) AS n FROM accounts WHERE status = 'ready'"
        ).fetchone()["n"]


def lease_map():
    """Return {ip: mac} from dnsmasq's lease file, cached for a few seconds.

    The provisioner cannot see the phone's L2 address from inside Docker, so the
    host lease file is mounted read-only at LEASES_PATH. dnsmasq writes it the
    moment a device joins, which makes MAC identity available before the visitor
    even opens the portal.
    """
    now = time.time()
    with LEASE_LOCK:
        if now - LEASE_CACHE["at"] < 5:
            return LEASE_CACHE["data"]
        data = {}
        try:
            with open(LEASES_PATH, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    parts = line.split()
                    if len(parts) < 3:
                        continue
                    try:
                        expires = int(parts[0])
                    except ValueError:
                        expires = 0
                    if expires and expires < now:
                        continue
                    data[parts[2].strip()] = parts[1].strip().lower()
        except OSError:
            pass
        LEASE_CACHE.update(at=now, data=data)
        return data


def mac_for_ip(ip):
    if not ip:
        return ""
    return lease_map().get(ip, "")


def rate_ok(ip):
    """Check only; a failed creation must not lock the visitor out."""
    now = time.time()
    with db() as con:
        con.execute("DELETE FROM rate WHERE ts < ?", (now - 3600,))
        rows = con.execute(
            "SELECT ts FROM rate WHERE ip = ? ORDER BY ts DESC", (ip,)
        ).fetchall()
        if rows and now - rows[0]["ts"] < RATE_MIN_SECONDS:
            return False, "Please wait a few seconds before creating another account."
        if len(rows) >= RATE_MAX_PER_HOUR:
            return False, "Too many accounts from this device. Ask the desk for help."
    return True, ""


def rate_record(ip):
    with db() as con:
        con.execute("INSERT INTO rate(ip, ts) VALUES (?, ?)", (ip, time.time()))


# ------------------------------------------------------------------ http utils
def basic_header():
    raw = f"{NC_USER}:{NC_PASS}".encode()
    return "Basic " + base64.b64encode(raw).decode()


def http_json(method, url, payload=None, headers=None, timeout=20, form=False):
    """Return (status, parsed-json-or-None, raw-text). HTTP errors are returned."""
    hdrs = {"Accept": "application/json"}
    body = None
    if payload is not None:
        if form:
            body = urllib.parse.urlencode(payload).encode()
            hdrs["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            body = json.dumps(payload).encode()
            hdrs["Content-Type"] = "application/json"
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, data=body, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read().decode("utf-8", "replace")
            code = r.status
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        code = e.code
    except Exception as e:  # connection refused, timeout, DNS, ...
        raise RuntimeError(f"cannot reach {url.split('/')[2]}: {e}") from e
    try:
        return code, json.loads(raw), raw
    except ValueError:
        return code, None, raw


# ------------------------------------------------------------------- nextcloud
def nc_create_user(username, pin, display):
    code, data, raw = http_json(
        "POST",
        f"{NC_URL}/ocs/v1.php/cloud/users",
        {"userid": username, "password": pin, "displayName": display},
        {"OCS-APIRequest": "true", "Authorization": basic_header()},
        form=True,
    )
    meta = ((data or {}).get("ocs") or {}).get("meta") or {}
    status = str(meta.get("statuscode", ""))
    if code == 200 and status in ("100", "200"):
        return
    message = meta.get("message") or raw.strip()[:200] or f"HTTP {code}"
    raise RuntimeError(message)


def nc_delete_user(username):
    try:
        http_json(
            "DELETE",
            f"{NC_URL}/ocs/v1.php/cloud/users/{urllib.parse.quote(username, safe='')}",
            headers={"OCS-APIRequest": "true", "Authorization": basic_header()},
        )
    except Exception as e:
        log.warning("could not roll back Nextcloud user %s: %s", username, e)


def nc_set_quota(username, quota="256 MB"):
    try:
        http_json(
            "PUT",
            f"{NC_URL}/ocs/v1.php/cloud/users/{urllib.parse.quote(username, safe='')}",
            {"key": "quota", "value": quota},
            {"OCS-APIRequest": "true", "Authorization": basic_header()},
            form=True,
        )
    except Exception:
        pass  # a quota is nice to have, not required for the demo


def dav_request(method, username, pin, path, body=None, content_type="text/plain; charset=utf-8", timeout=45):
    segs = "/".join(urllib.parse.quote(s, safe="") for s in path.split("/") if s)
    url = f"{NC_URL}/remote.php/dav/files/{urllib.parse.quote(username, safe='')}/{segs}"
    hdrs = {
        "Authorization": "Basic " + base64.b64encode(f"{username}:{pin}".encode()).decode(),
        "Accept": "*/*",
    }
    data = None
    if body is not None:
        data = body.encode("utf-8") if isinstance(body, str) else body
        hdrs["Content-Type"] = content_type
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception as e:
        log.warning("WebDAV %s %s/%s failed: %s", method, username, path, e)
        return 0


def nc_seed_private_folder(username, pin, display):
    folder = "My Private Space"
    code = dav_request("MKCOL", username, pin, folder)
    if code not in (201, 204, 405):  # 405 = already exists
        log.warning("MKCOL %s/%s -> %s", username, folder, code)
        return

    note = (
        f"Welcome, {display}.\n\n"
        "This folder belongs only to your account. Every visitor gets a separate\n"
        "login, so nobody else can open your files - and you cannot open theirs.\n\n"
        "Try it: upload a photo here, then log in with another visitor's account\n"
        "on a second device. Their Nextcloud has no way to see this folder.\n\n"
        f"Your name: {username}\n"
        f"Your PIN:  {pin}  (keep it private - it opens your files)\n\n"
        "NexVault - everything stays in this room.\n"
    )
    code = dav_request("PUT", username, pin, f"{folder}/READ-ME.txt", note)
    if code not in (201, 204):
        log.warning("PUT welcome file for %s -> %s", username, code)


# ------------------------------------------------------------------- web sso
def nc_login(username, pin):
    """Log into Nextcloud's web UI server-side, then hand the session to the browser.

    The login form needs a CSRF requesttoken from /login. We post the form, keep
    the resulting session cookies, and return them as Set-Cookie headers. Cookies
    are host-scoped, not port-scoped, so the browser will send them to Nextcloud
    on :8080 even though they were set by the portal on :8088.

    Returns (ok, [set-cookie headers], error). The PIN is never logged.
    """
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    ua = {"User-Agent": "AnnualDaySSO/1.0"}
    try:
        req = urllib.request.Request(f"{NC_URL}/login", headers=ua)
        with opener.open(req, timeout=10) as resp:
            html = resp.read().decode("utf-8", "replace")
        m = re.search(r'data-requesttoken="([^"]+)"', html)
        if not m:
            m = re.search(r'name="requesttoken"[^>]*value="([^"]+)"', html)
        if not m:
            return False, [], "no requesttoken on the Nextcloud login page"
        requesttoken = m.group(1)

        payload = urllib.parse.urlencode(
            {
                "user": username,
                "password": pin,
                "requesttoken": requesttoken,
                "timezone": "Asia/Kolkata",
                "timezone_offset": "5.5",
                "rememberme": "1",
            }
        ).encode()
        # Nextcloud's UI login rejects a POST without a trusted Origin header
        # (error "invalidOrigin"). "nextcloud" is in trusted_domains; this is a
        # server-to-server login, so that is the correct origin here.
        req = urllib.request.Request(
            f"{NC_URL}/login",
            data=payload,
            headers={
                **ua,
                "Content-Type": "application/x-www-form-urlencoded",
                "requesttoken": requesttoken,
                "Origin": NC_URL,
                "Referer": f"{NC_URL}/login",
            },
            method="POST",
        )
        try:
            with opener.open(req, timeout=20) as resp:
                final_url = resp.geturl()
                resp.read(2048)
        except urllib.error.HTTPError as exc:
            final_url = exc.geturl()
            exc.read(2048)
        # The POST follows Nextcloud's redirect; landing anywhere but /login
        # means the session is live (no second page render needed).
        if "/login" in urllib.parse.urlsplit(final_url).path:
            return False, [], "Nextcloud rejected the login"
    except Exception as exc:
        return False, [], str(exc)

    headers = []
    seen = set()
    for c in jar:
        if c.name in seen:
            continue
        seen.add(c.name)
        morsel = http.cookies.SimpleCookie()
        try:
            morsel[c.name] = c.value
        except Exception:
            continue
        item = morsel[c.name]
        item["path"] = "/"
        item["httponly"] = True
        item["samesite"] = "Lax"
        # No Domain (store for the portal host, which is the same host on :8080)
        # and no Secure (the demo is plain HTTP).
        headers.append(item.OutputString())
    if not any(h.startswith("oc_sessionPassphrase=") for h in headers):
        return False, [], "no Nextcloud session cookie was issued"
    return True, headers, ""


# ------------------------------------------------------- SSO session cache --
# A Nextcloud UI login costs ~2 s on the Pi (password hash + session + app
# token). Do it in the background as soon as the visitor's page asks for its
# account, and reuse the session for later "Open my files" taps, so the tap
# itself only costs a ~0.1 s validity check.
SSO_TTL = int(os.environ.get("SSO_CACHE_SECONDS", "43200"))  # re-validated on every use
_SSO = {}            # username -> (monotonic ts, [set-cookie headers])
_SSO_LOCK = threading.Lock()
_SSO_INFLIGHT = {}   # username -> threading.Event


def _session_alive(headers):
    """Cheap check that cached Nextcloud cookies are still a live session."""
    pairs = "; ".join(h.split(";", 1)[0] for h in headers)
    req = urllib.request.Request(
        f"{NC_URL}/ocs/v2.php/cloud/user?format=json",
        headers={"OCS-APIREQUEST": "true", "Cookie": pairs,
                 "User-Agent": "AnnualDaySSO/1.0", "Accept": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status == 200
    except Exception:
        return False


def sso_session(username, pin, validate=True):
    """Return (ok, cookies, why), from cache when possible. Thread-safe and
    de-duplicated: concurrent callers for one user share a single login."""
    while True:
        with _SSO_LOCK:
            hit = _SSO.get(username)
            if hit and time.monotonic() - hit[0] < SSO_TTL:
                cached = hit[1]
                break
            ev = _SSO_INFLIGHT.get(username)
            if ev is None:
                ev = threading.Event()
                _SSO_INFLIGHT[username] = ev
                owner = True
            else:
                owner = False
        if not owner:
            ev.wait(25)
            continue
        try:
            ok, cookies, why = nc_login(username, pin)
            with _SSO_LOCK:
                if ok:
                    _SSO[username] = (time.monotonic(), cookies)
                else:
                    _SSO.pop(username, None)
            return ok, cookies, why
        finally:
            with _SSO_LOCK:
                _SSO_INFLIGHT.pop(username, None)
            ev.set()
    if not validate or _session_alive(cached):
        return True, cached, ""
    with _SSO_LOCK:
        if _SSO.get(username, (0, None))[1] is cached:
            _SSO.pop(username, None)
    return sso_session(username, pin, validate=False)


def sso_prewarm(username, pin):
    """Fire-and-forget background login so the first tap is instant."""
    with _SSO_LOCK:
        hit = _SSO.get(username)
        if (hit and time.monotonic() - hit[0] < SSO_TTL - 120) or username in _SSO_INFLIGHT:
            return
    threading.Thread(target=sso_session, args=(username, pin, False),
                     daemon=True, name=f"sso-warm-{username}").start()


# -------------------------------------------------------------------- jellyfin
def jf_admin_token(force=False):
    if not (JF_USER and JF_PASS):
        return ""
    with JF_TOKEN_LOCK:
        if not force and JF_TOKEN["value"] and time.time() - JF_TOKEN["at"] < 3000:
            return JF_TOKEN["value"]
        header = (
            'MediaBrowser Client="AnnualDay Portal", Device="Raspberry Pi", '
            'DeviceId="annualday-provisioner", Version="1.0"'
        )
        code, data, _ = http_json(
            "POST",
            f"{JF_URL}/Users/AuthenticateByName",
            {"Username": JF_USER, "Pw": JF_PASS},
            {"Authorization": header},
        )
        token = (data or {}).get("AccessToken", "")
        if code == 200 and token:
            JF_TOKEN.update(value=token, at=time.time())
            return token
        log.warning("Jellyfin admin login failed (HTTP %s)", code)
        return ""


def jf_auth_header(token):
    return (
        'MediaBrowser Client="AnnualDay Portal", Device="Raspberry Pi", '
        f'DeviceId="annualday-provisioner", Version="1.0", Token="{token}"'
    )


def jf_create_user(username, pin):
    """Best effort: a Jellyfin outage must not cost the visitor their files."""
    try:
        token = jf_admin_token()
        if not token:
            return ""
        code, data, _ = http_json(
            "POST",
            f"{JF_URL}/Users/New",
            {"Name": username, "Password": pin},
            {"Authorization": jf_auth_header(token)},
        )
        if code in (200, 204) and isinstance(data, dict):
            jf_id = data.get("Id", "")
            policy = data.get("Policy") or {}
            if jf_id and policy:
                # Visitors: hidden from the login screen, cannot publish share
                # links, cannot remote-control other phones or delete media.
                policy.update({
                    "IsAdministrator": False, "IsHidden": True,
                    "EnablePublicSharing": False, "EnableSharedDeviceControl": False,
                    "EnableRemoteControlOfOtherUsers": False, "EnableContentDeletion": False,
                    "EnableCollectionManagement": False, "EnableSubtitleManagement": False,
                    "EnableLyricManagement": False, "LoginAttemptsBeforeLockout": 10,
                })
                pc, _, _ = http_json("POST", f"{JF_URL}/Users/{jf_id}/Policy", policy,
                                     {"Authorization": jf_auth_header(token)})
                if pc not in (200, 204):
                    log.warning("Jellyfin policy for %s not applied (HTTP %s)", username, pc)
            return jf_id
        log.warning("Jellyfin user %s not created (HTTP %s)", username, code)
    except Exception as e:
        log.warning("Jellyfin user %s not created: %s", username, e)
    return ""


# -------------------------------------------------------------------- admin CLI
def nc_list_users():
    code, data, _ = http_json(
        "GET",
        f"{NC_URL}/ocs/v1.php/cloud/users",
        headers={"OCS-APIRequest": "true", "Authorization": basic_header()},
    )
    users = (((data or {}).get("ocs") or {}).get("data") or {}).get("users") or []
    return users if code == 200 else []



# ------------------------------------------------------------- jellyfin sso
# The Jellyfin tile signs the visitor straight in, like "Open my files" does
# for Nextcloud. /jf-session (reached through the gateway on :8096, so the
# visitor's device cookie comes along) logs the visitor's own Jellyfin user in
# server-side and returns the token; a tiny page on :8096 stores it where the
# Jellyfin web app looks for it (localStorage "jellyfin_credentials").
_JF_SSO = {}
_JF_SSO_LOCK = threading.Lock()
_JF_INFO = {}


def jf_device_id(username):
    return "nexvault-" + hashlib.sha256(username.encode()).hexdigest()[:16]


def jf_server_info():
    if not _JF_INFO.get("Id"):
        code, data, _ = http_json("GET", f"{JF_URL}/System/Info/Public", timeout=5)
        if code == 200 and data:
            _JF_INFO.update(Id=data.get("Id", ""), Name=data.get("ServerName", "NexVault"))
    return _JF_INFO


def jf_visitor_session(username, pin):
    """Return (token, user_id) for the visitor's own Jellyfin account."""
    dev = jf_device_id(username)
    header = (f'MediaBrowser Client="Jellyfin Web", Device="NexVault phone", '
              f'DeviceId="{dev}", Version="10.11.0"')
    with _JF_SSO_LOCK:
        hit = _JF_SSO.get(username)
    if hit and time.time() - hit[2] < SSO_TTL:
        code, _, _ = http_json("GET", f"{JF_URL}/Users/{hit[1]}",
                               headers={"Authorization": f'{header}, Token="{hit[0]}"'}, timeout=5)
        if code == 200:
            return hit[0], hit[1]
    code, data, _ = http_json("POST", f"{JF_URL}/Users/AuthenticateByName",
                              {"Username": username, "Pw": pin}, {"Authorization": header})
    token = (data or {}).get("AccessToken", "")
    uid = ((data or {}).get("User") or {}).get("Id", "")
    if code != 200 or not token:
        log.warning("Jellyfin SSO for %s failed (HTTP %s)", username, code)
        return "", ""
    with _JF_SSO_LOCK:
        _JF_SSO[username] = (token, uid, time.time())
    return token, uid


def jf_list_users():
    token = jf_admin_token()
    if not token:
        return []
    code, data, _ = http_json(
        "GET", f"{JF_URL}/Users", headers={"Authorization": jf_auth_header(token)}
    )
    return data if code == 200 and isinstance(data, list) else []


def jf_delete_user(user_id):
    token = jf_admin_token()
    if not token or not user_id:
        return False
    try:
        code, _, _ = http_json(
            "DELETE",
            f"{JF_URL}/Users/{urllib.parse.quote(user_id, safe='')}",
            headers={"Authorization": jf_auth_header(token)},
        )
        return code in (200, 204)
    except Exception as e:
        log.warning("could not delete Jellyfin user %s: %s", user_id, e)
        return False


def list_accounts():
    with db() as con:
        rows = con.execute(
            "SELECT username, display, created, jf_id, status, ip, mac"
            " FROM accounts ORDER BY status, created"
        ).fetchall()
    print(f"  {'USER':<14} {'DISPLAY':<18} {'STATUS':<9} {'CREATED':<20} JELLYFIN")
    for r in rows:
        print(
            f"  {r['username']:<14} {r['display']:<18} {r['status']:<9} "
            f"{r['created']:<20} {'yes' if r['jf_id'] else 'no'}"
        )
    ready = sum(1 for r in rows if r["status"] == "ready")
    assigned = len(rows) - ready
    print(
        f"\n  {assigned} assigned + {ready} ready account(s) in {DB_PATH}"
    )


def purge_accounts():
    """Delete every visitor account from Nextcloud and Jellyfin, then the DB.

    Removes accounts recorded in the local DB, plus legacy guest/demo- names.
    The configured admin accounts are never touched.
    """
    prefixes = ("guest", "demo-")
    with db() as con:
        known = {r["username"] for r in con.execute("SELECT username FROM accounts").fetchall()}

    def managed(name):
        n = (name or "").lower()
        if n in known or n.startswith(prefixes):
            return True
        # New scheme: memorable word + 2-3 digits (e.g. mango42). Require the
        # word to be one of ours, so a real account like "john42" is never
        # mistaken for a visitor and deleted.
        m = re.match(r"^([a-z]{3,})[0-9]{2,3}$", n)
        return bool(m and m.group(1) in WORDS)

    removed_nc = 0
    for user in nc_list_users():
        if managed(user) and user != (NC_USER or "").lower() and user != NC_USER:
            nc_delete_user(user)
            removed_nc += 1
            log.info("deleted Nextcloud user %s", user)

    removed_jf = 0
    for u in jf_list_users():
        name = u.get("Name", "")
        if managed(name) and name != JF_USER:
            if jf_delete_user(u.get("Id", "")):
                removed_jf += 1
                log.info("deleted Jellyfin user %s", name)

    with db() as con:
        con.execute("DELETE FROM accounts")
        con.execute("DELETE FROM rate")
    print(f"  removed {removed_nc} Nextcloud user(s)")
    print(f"  removed {removed_jf} Jellyfin user(s)")
    print("  cleared the local account registry")


# --------------------------------------------------------------------- creation
def make_username():
    for _ in range(120):
        word = secrets.choice(WORDS)
        num = secrets.randbelow(90) + 10  # 10-99, easy to read/say
        candidate = f"{word}{num}"
        if not username_taken(candidate):
            return candidate, word.capitalize(), num
    for _ in range(200):
        word = secrets.choice(WORDS)
        num = secrets.randbelow(900) + 100  # 100-999 fallback
        candidate = f"{word}{num}"
        if not username_taken(candidate):
            return candidate, word.capitalize(), num
    raise RuntimeError("could not allocate a unique username")


def make_pin():
    for _ in range(300):
        candidate = str(secrets.randbelow(9000) + 1000)  # 1000-9999
        if not pin_taken(candidate):
            return candidate
    raise RuntimeError("could not allocate a unique 4-digit PIN")


def create_account(ip, user_agent, mac="", pool=False, warm=False):
    """Create one Nextcloud account and store it.

    pool=True builds a ready-to-hand-out account: no visitor identity, no rate
    limit, and the private folder is seeded synchronously so a visitor's first
    click is not the first slow WebDAV request.
    """
    if account_count() >= MAX_ACCOUNTS:
        raise RuntimeError("This demo has reached its account limit. Ask the desk for help.")
    if not pool:
        ok, why = rate_ok(ip)
        if not ok:
            raise RuntimeError(why)

    username, word, num = make_username()
    pin = make_pin()
    display = f"Visitor {word} {num}"
    status = "ready" if pool else "assigned"
    ip_value = "" if pool else (ip or "")[:64]
    mac_value = "" if pool else (mac or "")[:32]
    ua_value = "" if pool else (user_agent or "")[:200]

    # Create in Nextcloud first; if that fails, nothing is stored locally.
    try:
        nc_create_user(username, pin, display)
    except RuntimeError:
        raise
    except Exception as e:
        raise RuntimeError(f"Nextcloud did not accept the account: {e}") from e

    jf_id = ""
    try:
        nc_set_quota(username)
        jf_id = jf_create_user(username, pin)
        token = secrets.token_urlsafe(24)
        with db() as con:
            con.execute(
                "INSERT INTO accounts(token, username, pin, display, jf_id, created, ip, mac, status, user_agent)"
                " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    token,
                    username,
                    pin,
                    display,
                    jf_id or "",
                    datetime.now(timezone.utc).isoformat(timespec="seconds"),
                    ip_value,
                    mac_value,
                    status,
                    ua_value,
                ),
            )
        if not pool:
            rate_record(ip)
    except Exception:
        # Do not leave an orphan account behind.
        nc_delete_user(username)
        if jf_id:
            jf_delete_user(jf_id)
        raise

    if warm:
        # The first WebDAV access initialises the home from Nextcloud's
        # skeleton. Do it now so a real visitor never waits for that.
        nc_seed_private_folder(username, pin, display)
        # Log the spare account in now (~5 s with encryption on) and keep the
        # session, so even a visitor who taps "Open my files" the instant the
        # card appears is signed in immediately. Validated again on use.
        try:
            sso_session(username, pin, validate=False)
        except Exception as e:
            log.warning("pre-login for %s failed: %s", username, e)
    else:
        threading.Thread(
            target=nc_seed_private_folder, args=(username, pin, display), daemon=True
        ).start()

    log.info("created %s (%s) for %s", username, display, "ready pool" if pool else ip)
    return (
        {
            "user": username,
            "pin": pin,
            "display": display,
            "jellyfin": bool(jf_id),
        },
        token,
    )


def claim_pool_account(ip, mac, user_agent):
    """Atomically take the oldest ready account and attach a visitor identity."""
    with ASSIGN_LOCK, db() as con:
        row = con.execute(
            f"SELECT {ACCOUNT_COLS} FROM accounts WHERE status = 'ready'"
            " ORDER BY created LIMIT 1"
        ).fetchone()
        if not row:
            return None
        con.execute(
            "UPDATE accounts SET status = 'assigned', ip = ?, mac = ?, user_agent = ?"
            " WHERE token = ? AND status = 'ready'",
            ((ip or "")[:64], (mac or "")[:32], (user_agent or "")[:200], row["token"]),
        )
        con.commit()
        return row


def pool_fill_once(target=None):
    """Create one ready account, unless the pool already has enough."""
    target = POOL_TARGET if target is None else max(0, target)
    if ready_count() >= target or account_count() >= MAX_ACCOUNTS:
        return False
    with POOL_FILL_LOCK:
        if ready_count() >= target or account_count() >= MAX_ACCOUNTS:
            return False
        # One pool creator at a time, even across `docker exec` CLI processes.
        lock_path = os.path.join(DATA_DIR, "pool.lock")
        try:
            with open(lock_path, "w") as lock_file:
                fcntl.flock(lock_file, fcntl.LOCK_EX)
                try:
                    if ready_count() >= target or account_count() >= MAX_ACCOUNTS:
                        return False
                    create_account("", "", mac="", pool=True, warm=True)
                    return True
                finally:
                    fcntl.flock(lock_file, fcntl.LOCK_UN)
        except Exception as exc:
            log.warning("pool fill failed: %s", exc)
            return False


def warm_ready_sessions():
    """After a restart the session cache is empty: pre-login the spare accounts
    already on the shelf, one at a time, so instant hand-out stays instant."""
    time.sleep(5)
    with db() as con:
        rows = con.execute(
            "SELECT username, pin FROM accounts WHERE status = 'ready' ORDER BY created"
        ).fetchall()
    for r in rows:
        try:
            sso_session(r["username"], r["pin"], validate=False)
        except Exception as e:
            log.warning("pre-login for %s failed: %s", r["username"], e)
    log.info("pre-logged-in %d ready accounts", len(rows))


def pool_worker():
    """Keep a small buffer of fully warmed accounts ready for instant hand-out."""
    time.sleep(3)
    while True:
        try:
            while ready_count() < POOL_TARGET and account_count() < MAX_ACCOUNTS:
                if not pool_fill_once():
                    break
                time.sleep(1)
        except Exception:
            log.exception("ready-pool worker error")
        time.sleep(POOL_REFRESH_SECONDS)


# ----------------------------------------------------------------------- server
class Handler(BaseHTTPRequestHandler):
    server_version = "AnnualDayProvisioner/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # Keep the default access log, but never log request bodies (they hold no
        # secrets anyway) and never log cookies.
        log.info("%s %s", self.address_string(), fmt % args)

    # -- helpers -------------------------------------------------------------
    def cookie_token(self):
        raw = self.headers.get("Cookie", "")
        for part in raw.split(";"):
            key, _, value = part.strip().partition("=")
            if key == COOKIE_NAME:
                return value.strip()
        return ""

    def client_ip(self):
        real = (self.headers.get("X-Real-IP") or "").strip()
        return real or (self.client_address[0] if self.client_address else "")

    def public_host(self):
        raw = (self.headers.get("X-Forwarded-Host") or self.headers.get("Host") or "").strip()
        host = raw.split(",")[0].strip().split(":")[0]
        if re.fullmatch(r"(?:\d{1,3}\.){3}\d{1,3}", host):
            return host
        # The portal uses numeric IPs on purpose: iOS ignores .local names.
        return "192.168.42.1"

    def query_host(self):
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
        candidate = (query.get("host") or [""])[0].strip()
        if re.fullmatch(r"(?:\d{1,3}\.){3}\d{1,3}", candidate):
            return candidate
        return self.public_host()

    def account_json(self, row, extra=None):
        data = {
            "user": row["username"],
            "pin": row["pin"],
            "display": row["display"],
            "jellyfin": bool(row["jf_id"]),
        }
        if extra:
            data.update(extra)
        return data

    def cookie_for(self, token):
        return (
            f"{COOKIE_NAME}={token}; Path=/; Max-Age={COOKIE_MAX_AGE}; "
            "HttpOnly; SameSite=Lax"
        )

    def send_json(self, code, obj, cookie=None):
        body = json.dumps(obj, separators=(",", ":")).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Length", str(len(body)))
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        try:
            self.wfile.write(body)
        except BrokenPipeError:
            pass

    def send_redirect(self, url, cookies=None):
        self.send_response(302)
        self.send_header("Location", url)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", "0")
        for cookie in cookies or []:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()

    def drain_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if 0 < length <= 65536:
            try:
                self.rfile.read(length)
            except Exception:
                pass

    # -- routes --------------------------------------------------------------
    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/health":
            self.send_json(200, {"ok": True, "ready": ready_count()})
            return
        if path == "/storage":
            try:
                usage = shutil.disk_usage(STORAGE_PATH)
            except OSError as e:
                self.send_json(503, {"error": str(e)})
                return
            self.send_json(
                200,
                {
                    "free": usage.free,
                    "total": usage.total,
                    "free_gb": round(usage.free / 1e9, 1),
                    "total_gb": round(usage.total / 1e9, 1),
                },
            )
            return
        if path == "/me":
            ip = self.client_ip()
            mac = mac_for_ip(ip)
            row = find_visitor(self.cookie_token(), ip, mac)
            if row:
                touch_account(row["token"], ip, mac, self.headers.get("User-Agent", ""))
                self.send_json(
                    200, self.account_json(row), cookie=self.cookie_for(row["token"])
                )
            else:
                self.send_json(404, {"error": "no account yet"})
            return
        if path == "/jf-session":
            ip = self.client_ip()
            mac = mac_for_ip(ip)
            row = find_visitor(self.cookie_token(), ip, mac)
            if not row or not row["jf_id"]:
                self.send_json(404, {"ok": False})
                return
            touch_account(row["token"], ip, mac, self.headers.get("User-Agent", ""))
            token, uid = jf_visitor_session(row["username"], row["pin"])
            info = jf_server_info()
            if not token or not info.get("Id"):
                self.send_json(502, {"ok": False})
                return
            self.send_json(200, {"ok": True, "token": token, "user_id": uid,
                                 "server_id": info["Id"], "server_name": info.get("Name", "NexVault"),
                                 "device_id": jf_device_id(row["username"])})
            return
        if path == "/sso":
            ip = self.client_ip()
            mac = mac_for_ip(ip)
            host = self.query_host()
            row = find_visitor(self.cookie_token(), ip, mac)
            if not row:
                self.send_redirect(f"http://{host}:{PORTAL_PUBLIC_PORT}/")
                return
            touch_account(row["token"], ip, mac, self.headers.get("User-Agent", ""))
            ok, cookies, why = sso_session(row["username"], row["pin"])
            if ok:
                self.send_redirect(
                    f"http://{host}:{NC_PUBLIC_PORT}/apps/files/", cookies
                )
            else:
                log.warning("SSO login for %s failed: %s", row["username"], why)
                self.send_redirect(f"http://{host}:{NC_PUBLIC_PORT}/login")
            return
        if path == "/":
            self.send_json(
                200,
                {
                    "service": "annualday-provisioner",
                    "accounts": account_count(),
                    "ready": ready_count(),
                },
            )
            return
        self.send_json(404, {"error": "not found"})

    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if path != "/account":
            self.send_json(404, {"error": "not found"})
            return
        self.drain_body()

        ip = self.client_ip()
        mac = mac_for_ip(ip)
        user_agent = self.headers.get("User-Agent", "")

        # One browser/device = one account. Cookie first, then the DHCP MAC, then
        # the lease IP. This is what makes a returning visitor see the same PIN.
        existing = find_visitor(self.cookie_token(), ip, mac)
        if existing:
            touch_account(existing["token"], ip, mac, user_agent)
            self.send_json(
                200,
                self.account_json(existing, {"existing": True}),
                cookie=self.cookie_for(existing["token"]),
            )
            sso_prewarm(existing["username"], existing["pin"])
            return

        # Instant path: take a fully pre-warmed account off the ready shelf.
        pooled = claim_pool_account(ip, mac, user_agent)
        if pooled:
            self.send_json(
                200,
                self.account_json(pooled, {"existing": False}),
                cookie=self.cookie_for(pooled["token"]),
            )
            sso_prewarm(pooled["username"], pooled["pin"])
            return

        # Slow fallback only when the pool is empty (e.g. right after a purge).
        with CREATE_LOCK:
            existing = find_visitor(self.cookie_token(), ip, mac)
            if existing:
                touch_account(existing["token"], ip, mac, user_agent)
                self.send_json(
                    200,
                    self.account_json(existing, {"existing": True}),
                    cookie=self.cookie_for(existing["token"]),
                )
                return
            try:
                account, token = create_account(ip, user_agent, mac=mac)
            except RuntimeError as e:
                log.warning("account creation failed for %s: %s", ip, e)
                self.send_json(
                    429
                    if "wait" in str(e).lower() or "too many" in str(e).lower()
                    else 502,
                    {"error": str(e)},
                )
                return
            except Exception as e:
                log.exception("unexpected provisioning error")
                self.send_json(500, {"error": f"unexpected error: {e}"})
                return

        self.send_json(200, account, cookie=self.cookie_for(token))


def main():
    init_db()

    # Management commands, run through `docker exec ad_provisioner ...`:
    #   python server.py --list
    #   python server.py --purge --yes
    if "--list" in os.sys.argv:
        list_accounts()
        return
    if "--purge" in os.sys.argv:
        if "--yes" not in os.sys.argv:
            print("refusing to purge without --yes", file=os.sys.stderr)
            raise SystemExit(2)
        purge_accounts()
        return
    if "--fill-pool" in os.sys.argv:
        try:
            idx = os.sys.argv.index("--fill-pool")
            target = int(os.sys.argv[idx + 1]) if idx + 1 < len(os.sys.argv) else POOL_TARGET
        except (IndexError, ValueError):
            target = POOL_TARGET
        for _ in range(max(0, target)):
            if ready_count() >= target:
                break
            if not pool_fill_once(target):
                break
        list_accounts()
        return

    log.info(
        "listening on 0.0.0.0:%s (db=%s, max=%s, ready target=%s)",
        PORT,
        DB_PATH,
        MAX_ACCOUNTS,
        POOL_TARGET,
    )
    if not (NC_USER and NC_PASS):
        log.error("NEXTCLOUD_ADMIN_USER / NEXTCLOUD_ADMIN_PASSWORD are empty")
    else:
        threading.Thread(target=pool_worker, daemon=True, name="ready-pool").start()
        threading.Thread(target=warm_ready_sessions, daemon=True, name="warm-sessions").start()
    if not (JF_USER and JF_PASS):
        log.warning("Jellyfin admin credentials are empty - only Nextcloud accounts will be created")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
