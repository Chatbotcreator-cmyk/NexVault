#!/usr/bin/env bash
# ==============================================================================
#  09-portal.sh  --  NexVault
#
#  Builds and publishes the visitor welcome page (the "landing page" a guest
#  sees). It:
#
#    1. measures the Pi's Wi-Fi address and SSID (what visitors will type)
#    2. probes each showcase service so the page shows a true up/down state
#    3. renders portal/index.html.in and portal/nginx.conf.in with real values
#    4. generates QR codes for a printed demo card
#    5. brings up the ad_portal container and verifies it answers
#
#  Everything it writes is committed-friendly: the only credential on the page
#  is the Wi-Fi password, which is printed on the visitor card anyway. Per-visitor
#  accounts are created on demand by the provisioner (see provisioner/server.py)
#  and their PINs are never written into a tracked file. Do NOT publish this
#  page to the open internet.
#
#  Usage:
#    bash scripts/09-portal.sh              # render + deploy + verify
#    bash scripts/09-portal.sh --render     # re-render files only, no docker
#    bash scripts/09-portal.sh --qr         # regenerate QR codes + print card
#    bash scripts/09-portal.sh --check      # verify the page is answering
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
cd "$ROOT"

MODE=deploy
case "${1:-}" in
  --render)  MODE=render ;;
  --qr)      MODE=qr ;;
  --check)   MODE=check ;;
  --prepare) MODE=prepare ;;
  -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
esac

source "$ROOT/config/project.env"
[[ -r "$ROOT/config/secrets.env" ]] && source "$ROOT/config/secrets.env"

OUT_HTML="$ROOT/portal/index.html"
OUT_CONF="$ROOT/portal/nginx.conf"
QR_DIR="$ROOT/portal/qr"

# ---- the friendly name -------------------------------------------------------
# Visitors type this instead of an IP. It is published over mDNS by
# avahi-daemon (see portal/avahi-daemon.conf), so no DHCP/DNS change on the
# router is needed - every device on the same Wi-Fi discovers it by itself.
HOST_SHORT="$(hostname -s 2>/dev/null || echo annualday)"
HOSTNAME="${HOST_SHORT}.local"

# Verify the name resolves before advertising it on the page. A page showing a
# name that does not work is worse than one showing an IP.
if ! getent hosts "$HOSTNAME" >/dev/null 2>&1 \
   && ! avahi-resolve -4 -n "$HOSTNAME" >/dev/null 2>&1; then
  warn "'$HOSTNAME' does not resolve here - fix avahi-daemon before the demo"
fi

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; N=""; fi
step() { echo; echo "${B}== $*${N}"; }
ok()   { echo "${G}   [ok]${N} $*"; }
warn() { echo "${Y}   [warn]${N} $*"; }
fail() { echo "${R}   [ERR]${N} $*" >&2; }

# --------------------------------------------------------------- measurements --
wifi_ip()  { ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1; }
eth_ip()   { ip -4 -o addr show eth0  2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1; }
wifi_ssid() {
  local con
  con="$(nmcli -t -f DEVICE,CONNECTION device 2>/dev/null | awk -F: '$1=="wlan0"{print $2}')"
  [[ -n "$con" ]] && nmcli -t -f 802-11-wireless.ssid con show "$con" 2>/dev/null | cut -d: -f2-
}
# The AP's WPA2 passphrase, read back from NetworkManager (works as the normal
# user). It goes into the Wi-Fi QR and the printed card - never into git.
wifi_psk() {
  local con
  con="$(nmcli -t -f DEVICE,CONNECTION device 2>/dev/null | awk -F: '$1=="wlan0"{print $2}')"
  [[ -n "$con" ]] && nmcli --show-secrets -g 802-11-wireless-security.psk connection show "$con" 2>/dev/null
}

# The box is adaptive: advertise whichever network is alive so the page, the
# name and the printed link always point at a real, reachable address.
WIP="$(wifi_ip)"
WPIN=""
if [[ -n "$WIP" ]]; then
  SSID="$(wifi_ssid)"
  [[ -n "$SSID" ]] || SSID="Wi-Fi"
  WPIN="$(wifi_psk)"
  # nmcli sometimes refuses --show-secrets to a desktop user even though the
  # value is printed on the visitor card anyway. Keep a config fallback so the
  # page never says "(ask the desk)" by accident.
  [[ -n "$WPIN" ]] || WPIN="${HOTSPOT_PASSWORD:-}"
else
  WIP="$(eth_ip)"
  SSID="wired network"
fi

# The top Nextcloud tile deliberately uses a SECOND host address. Browser
# cookies are host-scoped, not port-scoped, so a different IP gives it a clean
# cookie jar: it always shows the Nextcloud login page, while "Open my files"
# auto-signs in through the portal host. If the alias is absent, fall back to
# the main address (the tile then shares the session - still works, just not
# the forced-login demo behaviour).
NC_LOGIN_IP="$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -x '192.168.42.2' | head -1)"
[[ -n "$NC_LOGIN_IP" ]] || NC_LOGIN_IP="$WIP"

# Probe a service. Prints a short human status used in the page badge.
probe() {
  local url="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "$url" 2>/dev/null)"
  case "$code" in
    200|302|301) echo "online" ;;
    000)         echo "unreachable" ;;
    *)           echo "http ${code}" ;;
  esac
}

# ------------------------------------------------------------------- rendering --
render() {
  mkdir -p "$QR_DIR"

  local nc jf ku
  nc="$(probe "http://127.0.0.1:${NEXTCLOUD_PORT}/status.php")"
  jf="$(probe "http://127.0.0.1:${JELLYFIN_PORT}/health")"
  ku="$(probe "http://127.0.0.1:${KUMA_PORT}/")"

  step "Rendering the visitor page"
  [[ -n "$WIP" ]] || { warn "no LAN address found - falling back to 127.0.0.1 (page will not work for visitors)"; WIP="127.0.0.1"; }

  # A tiny python renderer avoids sed quoting bugs with slashes and ampersands.
  # Ports and tags come from config/project.env - never hardcode them here.
  python3 - "$ROOT" "$WIP" "$NC_LOGIN_IP" "$SSID" "$WPIN" "$HOSTNAME" "$nc" "$jf" "$ku" \
             "$NEXTCLOUD_PORT" "$JELLYFIN_PORT" "$KUMA_PORT" "$KUMA_STATUS_SLUG" "$PORTAL_PORT" \
             "$NEXTCLOUD_TAG" "$JELLYFIN_TAG" "$POSTGRES_TAG" "$REDIS_TAG" \
             "$DATA_ROOT" "$OUT_HTML" "$OUT_CONF" <<'PY'
import sys, pathlib, datetime, shutil
(root, wip, nc_login_ip, ssid, wpin, host, nc, jf, ku,
 nc_port, jf_port, ku_port, kuma_slug, portal_port,
 nc_tag, jf_tag, pg_tag, redis_tag, data_root, out_html, out_conf) = sys.argv[1:22]
root = pathlib.Path(root)

# Static snapshot for visitors with JavaScript disabled; the account/storage
# script refreshes this from /api/storage without a page reload.
try:
    _du = shutil.disk_usage(data_root)
    storage_free = f"{_du.free / 1e9:.1f} GB"
    storage_total = f"{_du.total / 1e9:.1f} GB"
    storage_pct = max(0, min(100, round(_du.used * 100 / _du.total)))
except OSError:
    storage_free, storage_total, storage_pct = "—", "—", 0

# ---- HTML ------------------------------------------------------------------
html = (root / "portal/index.html.in").read_text()
for token, value in {
    "@WIFI_SSID@":        ssid,
    "@WIFI_PIN@":         wpin or "(ask the desk)",
    "@WIFI_IP@":          wip,
    "@NC_LOGIN_IP@":      nc_login_ip,
    "@HOSTNAME@":         host,
    "@NEXTCLOUD_PORT@":   nc_port,
    "@JELLYFIN_PORT@":    jf_port,
    "@KUMA_PORT@":        ku_port,
    "@KUMA_SLUG@":        kuma_slug,
    "@PORTAL_PORT@":      portal_port,
    "@STORAGE_FREE@":     storage_free,
    "@STORAGE_TOTAL@":    storage_total,
    "@STORAGE_PCT@":      str(storage_pct),
    "@NEXTCLOUD_TAG@":    nc_tag,
    "@JELLYFIN_TAG@":     jf_tag,
    "@POSTGRES_TAG@":     pg_tag,
    "@REDIS_TAG@":        redis_tag,
    # Per-tile status pills: probe() returns "online", "unreachable" or "http N".
    # Normalise to up/down so the template only ever sees the two pill states.
    "@NC_CLS@":           "up" if nc == "online" else "down",
    "@NC_LBL@":           "online" if nc == "online" else "down",
    "@JF_CLS@":           "up" if jf == "online" else "down",
    "@JF_LBL@":           "online" if jf == "online" else "down",
    "@KU_CLS@":           "up" if ku == "online" else "down",
    "@KU_LBL@":           "online" if ku == "online" else "down",
    # Hero banner reflects all three probes, so one banner stays honest.
    "@ALL_CLS@":          "up" if nc == jf == ku == "online" else "down",
    "@ALL_LBL@":          "all systems go" if nc == jf == ku == "online" else "some services are down",
    "@RENDER_TS@":        datetime.datetime.now().strftime("%d %b %H:%M"),
}.items():
    html = html.replace(token, value)
pathlib.Path(out_html).write_text(html)

# ---- nginx conf ------------------------------------------------------------
conf = (root / "portal/nginx.conf.in").read_text()
# Captive redirects must be absolute: a protocol-relative "//" keeps the probe
# hostname (connectivitycheck.gstatic.com) in the address bar, which breaks the
# portal's per-service links. Send the phone straight to the Pi's real URL.
conf = conf.replace("@PORTAL_URL@", f"http://{wip}/")
conf = conf.replace("@PORTAL_PATH@", "/")
pathlib.Path(out_conf).write_text(conf)
print("templates rendered")
PY

  if [[ -z "$WPIN" ]]; then
    warn "could not read the Wi-Fi passphrase from NetworkManager - QR will be skipped"
  fi

  # App icons + PWA manifest live in the same always-mounted static dir as the
  # QR codes, so every render refreshes them too (no compose change needed).
  if python3 "$ROOT/scripts/gen-portal-icons.py" "$QR_DIR"; then
    ok "icons + manifest refreshed in $(basename "$QR_DIR")/"
  else
    warn "icon/manifest generation skipped (is Pillow installed?)"
  fi

  ok "wrote $(basename "$OUT_HTML") (visitor: http://${WIP}/)"
  ok "wrote $(basename "$OUT_CONF")"
}

# ------------------------------------------------------------------------ QR --
make_qr() {
  step "Generating QR codes"
  mkdir -p "$QR_DIR"
  [[ -n "$WIP" ]] || { warn "no Wi-Fi address yet - skipping QR codes"; return 0; }
  if ! command -v qrencode >/dev/null 2>&1; then
    warn "qrencode not installed (apt install qrencode) - skipping QR codes"
    return 0
  fi
  local qr
  qr() {  # qr <file> <payload>
    qrencode -t PNG -s 8 -m 2 -o "$QR_DIR/$1" "$2" 2>/dev/null \
      && ok "QR $1 -> $2" || warn "QR generation failed for $1"
  }
  # ZXing's WIFI: payload: backslash-escape \ ; , " : in the SSID and passphrase.
  wifi_qr_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//;/\\;}"; s="${s//,/\\,}"
    s="${s//\"/\\\"}"; s="${s//:/\\:}"
    printf '%s' "$s"
  }
  if [[ -n "$WPIN" ]]; then
    qr wifi.png "WIFI:T:WPA;S:$(wifi_qr_escape "$SSID");P:$(wifi_qr_escape "$WPIN");;"
  else
    warn "no Wi-Fi passphrase - wifi.png not generated"
  fi
  # QR codes carry the raw IP on purpose. iOS refuses to browse to a .local
  # name, so a code pointing at annualday.local would simply fail on the most
  # likely visitor device. An IP always works, on every phone, anywhere on the
  # network. The pretty name is still printed on the page and the demo card.
  qr portal.png    "http://${WIP}/"
  # Files lands in the Files app, not Nextcloud's dashboard default. Same for
  # the tile: the dashboard is the first thing a logged-in visitor sees at the
  # root, and the tile says "files" for a reason.
  qr nextcloud.png "http://${WIP}:${NEXTCLOUD_PORT}/apps/files/"
  qr jellyfin.png  "http://${WIP}:${JELLYFIN_PORT}/"
  qr kuma.png      "http://${WIP}:${KUMA_PORT}/status/${KUMA_STATUS_SLUG}"
}

print_card() {
  [[ -n "$WIP" ]] || return 0
  cat <<EOF

${B}==============================================================${N}
${B}   VISITOR CARD  -  print on card stock (A6)${N}
${B}==============================================================${N}

   ${B}1.${N} Network            : ${B}${SSID}${N}
       Wi-Fi password     : ${B}${WPIN:-<not set>}${N}
       Join QR            : ${QR_DIR}/wifi.png

   ${B}2.${N} Open in a browser   : ${B}http://${WIP}${N}
      ${Y}(this numeric address is the one to type on iPhone/iPad)${N}

   ${B}3.${N} Tap "Get my account". Your ID and PIN are prepared
       automatically when the page opens, so the button reveals
       them instantly. Every visitor gets a different username and
       4-digit PIN; their files are private.

   No "Sign in to network" sheet is needed. Mobile data can stay on:
   this cloud is local-only, so "no internet" is expected. If the phone
   is stubborn, turn Private DNS off and type the address above.

   ${B}Nothing you upload leaves this room.${N}
${B}==============================================================${N}

EOF
}

# ------------------------------------------------------------------- deploy --
deploy() {
  render
  make_qr

  step "Starting the portal container"
  if ! command -v docker >/dev/null 2>&1; then
    fail "docker not found - run scripts/00-bootstrap-root.sh first"; return 1
  fi
  # shellcheck disable=SC1091
  ( source "$ROOT/docker/.env" 2>/dev/null
    cd "$ROOT/docker"
    sg docker -c "docker compose up -d portal" ) >/tmp/portal-up.log 2>&1
  if [[ $? -ne 0 ]]; then
    fail "docker compose up portal failed:"; tail -20 /tmp/portal-up.log; return 1
  fi
  ok "ad_portal started"

  # Give nginx a moment to bind, then verify it answers.
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "http://127.0.0.1:${PORTAL_PORT}/health" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "portal health endpoint answers on 127.0.0.1:${PORTAL_PORT}"
  else
    warn "portal health returned ${code} - check: sg docker -c 'docker logs ad_portal'"
  fi

  step "Verifying the visitor path (via the Wi-Fi address)"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "http://${WIP}:${PORTAL_PORT}/" 2>/dev/null)"
  if [[ "$code" == "200" ]]; then
    ok "page reachable at http://${WIP}:${PORTAL_PORT}/"
  else
    warn "page returned ${code} at http://${WIP}:${PORTAL_PORT}/"
  fi

  # Captive probes answer "validated" on purpose. That stops Android/iOS from
  # opening their "Sign in to network" sheet and keeps this Wi-Fi as the default
  # network, so a visitor can type the numeric address in a normal browser.
  local probe
  probe="$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "http://127.0.0.1:${PORTAL_PORT}/generate_204" 2>/dev/null)"
  if [[ "$probe" == "204" ]]; then
    ok "captive probe /generate_204 is validated (no phone sign-in sheet)"
  else
    warn "/generate_204 returned ${probe} (expected 204)"
  fi

  print_card
}

# ------------------------------------------------------------------- prepare --
# An app behind a reverse proxy has to be told its web root, otherwise it emits
# URLs without the /files or /watch prefix and the page loses its styling or
# refuses to log in. This sets that up once.
prepare() {
  step "Telling Nextcloud it is reached by name"
  if ! command -v docker >/dev/null 2>&1; then
    fail "docker not found"; return 1
  fi
  local occ="docker exec -u www-data ad_nextcloud php occ"

  # Nextcloud answers 400 to its own front page for any Host it does not
  # recognise, so "annualday.local" has to be a trusted domain.
  if sg docker -c "$occ config:system:set trusted_domains 1 --value=$HOSTNAME" >/dev/null 2>&1; then
    ok "Nextcloud trusts '$HOSTNAME'"
  else
    warn "could not add '$HOSTNAME' to Nextcloud trusted_domains"
  fi
  if sg docker -c "$occ config:system:set overwrite.cli.url --value=http://$HOSTNAME:$NEXTCLOUD_PORT" >/dev/null 2>&1; then
    ok "CLI URL points at the name"
  else
    warn "could not set overwrite.cli.url"
  fi

  # The live visitor address (the AP IP, normally 192.168.42.1) must also be
  # trusted: iPhone/iPad users cannot resolve .local so they type the IP, and
  # Nextcloud answers 400 ("untrusted domain") for any Host it does not know.
  local visitor="$WIP" extra="$NC_LOGIN_IP" idx
  # Append after the last existing entry. Hard-coded indices can overwrite a
  # previously-added visitor address when the list grows.
  idx="$(sg docker -c "$occ config:system:get trusted_domains" 2>/dev/null | wc -l)"
  for visitor in "$visitor" "$extra"; do
    [[ -n "$visitor" ]] || continue
    sg docker -c "$occ config:system:get trusted_domains" 2>/dev/null | grep -qx "$visitor" && continue
    if sg docker -c "$occ config:system:set trusted_domains $idx --value=$visitor" >/dev/null 2>&1; then
      ok "Nextcloud trusts visitor address '$visitor'"
      idx=$((idx + 1))
    else
      warn "could not add '$visitor' to Nextcloud trusted_domains"
    fi
  done
  if [[ "$NC_LOGIN_IP" != "$WIP" ]]; then
    ok "top Nextcloud tile uses $NC_LOGIN_IP (separate cookie host, always asks to log in)"
  fi

  # We deliberately leave the web root EMPTY. Nextcloud has exactly one web root:
  # setting it to /files rewrites every asset URL to /files/... and then the app
  # only works through the portal proxy, which breaks the direct :8080 entry -
  # and that direct entry is the proven fallback on demo day. An empty web root
  # keeps BOTH usable:
  #     http://annualday.local/files/...   (portal proxy, cosmetic)
  #     http://annualday.local:8080/...    (direct, recommended)
  # The cost of this choice is stated in vault/02-Installation-Guide.
  if sg docker -c "$occ config:system:set overwritewebroot --value=''" >/dev/null 2>&1; then
    ok "Nextcloud web root left empty, direct port keeps working"
  else
    warn "could not reset overwritewebroot"
  fi
}

# --------------------------------------------------------------------- check --
check() {
  step "Portal check"
  if command -v docker >/dev/null 2>&1; then
    sg docker -c "docker ps --filter name=ad_portal --format '{{.Names}}  {{.Status}}'" 2>/dev/null || true
  fi
  local base="http://127.0.0.1:${PORTAL_PORT}" code

  check_one() {  # check_one <label> <url> <expect: 200|any>
    local got
    got="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$2" 2>/dev/null)"
    if [[ "$3" == "any" ]]; then
      [[ "$got" == "200" ]] && ok "$1 -> $got" || warn "$1 -> $got (expected 200)"
    else
      [[ "$got" == "$3" ]] && ok "$1 -> $got" || warn "$1 -> $got (expected $3)"
    fi
  }

  check_one "health"        "$base/health"        200
  check_one "welcome page"  "$base/"              200
  check_one "QR image"      "$base/qr/portal.png" 200
  check_one "android probe (validated)" "$base/generate_204" 204
  check_one "ios probe (validated)"     "$base/hotspot-detect.html" any

  step "Apps on their own published ports (the supported entry points)"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://127.0.0.1:${NEXTCLOUD_PORT}/status.php")"
  [[ "$code" == "200" ]] && ok "Nextcloud :$NEXTCLOUD_PORT -> $code" || warn "Nextcloud -> $code"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://127.0.0.1:${JELLYFIN_PORT}/health")"
  [[ "$code" == "200" ]] && ok "Jellyfin :$JELLYFIN_PORT -> $code" || warn "Jellyfin -> $code"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://127.0.0.1:${KUMA_PORT}/")"
  [[ "$code" == "200" || "$code" == "302" ]] && ok "Uptime Kuma :$KUMA_PORT -> $code" || warn "Uptime Kuma -> $code"

  step "Name resolution"
  local resolved wifi eth
  resolved="$(avahi-resolve -4 -n "$HOSTNAME" 2>/dev/null | awk '{print $2}')"
  wifi="$(wifi_ip)"
  eth="$(eth_ip)"
  if [[ -n "$resolved" ]]; then
    ok "$HOSTNAME -> $resolved"
    [[ ":${wifi}:${eth}:" == *":$resolved:"* ]] \
      || warn "$HOSTNAME points at $resolved, which is not live on this box (${wifi:-wlan0-down}, ${eth:-eth0-down})"
  else
    warn "$HOSTNAME does not resolve (is avahi-daemon running?)"
  fi
}

case "$MODE" in
  render)  render; make_qr ;;
  qr)      make_qr; print_card ;;
  prepare) prepare ;;
  check)   check ;;
  deploy)  prepare; deploy; check ;;
esac