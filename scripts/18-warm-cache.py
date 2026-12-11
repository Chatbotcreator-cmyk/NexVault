#!/usr/bin/env python3
"""
18-warm-cache.py  --  NexVault: fill the gateway's RAM cache after a (re)start.

The portal's nginx keeps the apps' fixed files (scripts, styles, fonts, icons)
in a tmpfs cache, which is empty after every boot. This script fetches what a
phone will need - Nextcloud's login + files pages, Jellyfin's web app and the
status page - through the gateway exactly like a phone would, so the FIRST
visitor of the day is as fast as the hundredth.

Run by annualday-cloud.service after `docker compose up`, or by hand:
    python3 scripts/18-warm-cache.py
Needs no third-party modules. Reads the Nextcloud admin login from
config/secrets.env / docker/.env only to render the files page once.
"""
import base64, gzip, json, os, re, sys, time, urllib.error, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def env():
    vals = {}
    for f in ("config/project.env", "docker/.env", "config/secrets.env"):
        try:
            for line in open(os.path.join(ROOT, f)):
                m = re.match(r'\s*(?:export\s+)?([A-Z0-9_]+)=(.*)', line)
                if m:
                    vals[m.group(1)] = m.group(2).strip().strip('"').strip("'")
        except OSError:
            pass
    return vals


E = env()
HOST = "127.0.0.1"
NC = f"http://{HOST}:{E.get('NEXTCLOUD_PORT', '8080')}"
JF = f"http://{HOST}:{E.get('JELLYFIN_PORT', '8096')}"
KU = f"http://{HOST}:{E.get('KUMA_PORT', '3001')}"
SLUG = E.get("KUMA_SLUG", "annualday")
UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Safari/604.1"


def fetch(url, headers=None, timeout=60):
    h = {"Accept-Encoding": "gzip", "User-Agent": UA}
    h.update(headers or {})
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=h), timeout=timeout) as r:
            raw = r.read()
            body = gzip.decompress(raw) if r.headers.get("Content-Encoding") == "gzip" else raw
            return r.status, body, r.headers.get("X-Cache", "")
    except urllib.error.HTTPError as e:
        return e.code, b"", ""
    except Exception:
        return 0, b"", ""


def assets(page_url, html):
    found = set()
    for m in re.finditer(r'(?:src|href)="([^"]+)"', html.decode("utf-8", "replace")):
        v = m.group(1).replace("&amp;", "&")
        if (re.search(r'\.(?:js|mjs|css|woff2?|png|svg|webp|jpe?g|ico|json)(?:\?|$)', v)
                or "/apps/theming/" in v):  # theme CSS, logo, icon, manifest
            found.add(urllib.parse.urljoin(page_url, v))
    return found


def wait_up(url, seconds=300):
    end = time.time() + seconds
    while time.time() < end:
        if fetch(url, timeout=5)[0] in (200, 302):
            return True
        time.sleep(3)
    return False


def warm(label, page_url, headers=None):
    st, html, _ = fetch(page_url, headers)
    if st != 200:
        print(f"  {label:10} skipped (HTTP {st})")
        return []
    urls = assets(page_url, html)
    # One level of CSS url(...) (fonts, icons).
    with ThreadPoolExecutor(4) as ex:
        res = list(ex.map(lambda u: (u,) + fetch(u), sorted(urls)))
    more = set()
    for u, s2, body, _ in res:
        if u.split("?")[0].endswith(".css"):
            for m in re.finditer(rb'url\(["\']?([^)"\']+)', body):
                v = m.group(1).decode("utf-8", "replace")
                if not v.startswith("data:"):
                    more.add(urllib.parse.urljoin(u, v))
    with ThreadPoolExecutor(4) as ex:
        res += list(ex.map(lambda u: (u,) + fetch(u), sorted(more - urls)))
    ok = sum(1 for r in res if r[1] == 200)
    print(f"  {label:10} {ok}/{len(res)} files cached")
    return [u for u, s2, *_ in res if s2 == 200 and u in urls
            and re.search(r'\.(?:js|mjs|css)(?:\?|$)', u)]


def main():
    print("NexVault: warming the gateway cache")
    for name, url in (("nextcloud", f"{NC}/status.php"), ("jellyfin", f"{JF}/health"),
                      ("kuma", f"{KU}/status/{SLUG}")):
        if not wait_up(url):
            print(f"  {name} not answering - skipped")
    warm("nc-login", f"{NC}/login")
    pre = {}
    user, pw = E.get("NEXTCLOUD_ADMIN_USER"), E.get("NEXTCLOUD_ADMIN_PASSWORD")
    if user and pw:
        auth = base64.b64encode(f"{user}:{pw}".encode()).decode()
        pre[NC] = warm("nc-files", f"{NC}/apps/files/", {"Authorization": f"Basic {auth}", "OCS-APIREQUEST": "true"})
    pre[JF] = warm("jellyfin", f"{JF}/web/")
    warm("kuma", f"{KU}/status/{SLUG}")
    write_prefetch(pre)
    return 0


def write_prefetch(pre):
    """portal/prefetch.json: the app bundles the homepage quietly pre-loads
    into the phone's browser cache, so "Open my files" and Jellyfin open
    without a 2-3 MB download. Paths only, keyed by port: the page adds the
    host the visitor is using. Admin-only Nextcloud bundles are skipped."""
    out = {}
    for base, urls in pre.items():
        port = base.rsplit(":", 1)[1]
        paths = sorted({u[len(base):] for u in urls if u.startswith(base + "/")})
        out[port] = [p for p in paths if not re.search(r'/(?:settings|admin|updatenotification|logreader|serverinfo|theming)[-/]', p)]
    if not any(out.values()):
        return
    tmp = os.path.join(ROOT, "portal", "assets", ".prefetch.json.tmp")
    with open(tmp, "w") as f:
        json.dump(out, f, separators=(",", ":"))
    os.chmod(tmp, 0o644)
    os.replace(tmp, os.path.join(ROOT, "portal", "assets", "prefetch.json"))
    print("  prefetch   " + ", ".join(f":{k} {len(v)} files" for k, v in out.items()))


if __name__ == "__main__":
    sys.exit(main())
