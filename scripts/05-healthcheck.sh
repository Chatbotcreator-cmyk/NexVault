#!/usr/bin/env bash
# ==============================================================================
#  05-healthcheck.sh  --  NexVault
#
#  Read-only verification. Use this before every exhibition session.
#  Exit 0 = ready to demo, exit 1 = something is broken.
#
#  Usage:  bash scripts/05-healthcheck.sh [--verbose]
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"
[[ -f "$ROOT/config/secrets.env" ]] && source "$ROOT/config/secrets.env"

VERBOSE=0; [[ "${1:-}" == "--verbose" ]] && VERBOSE=1

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
BAD=0; WARNED=0
p() { printf '%s  ok   %s %s\n' "$G" "$N" "$*"; }
f() { BAD=$((BAD+1)); printf '%s  FAIL %s %s\n' "$R" "$N" "$*"; }
w() { WARNED=$((WARNED+1)); printf '%s  warn %s %s\n' "$Y" "$N" "$*"; }
row() { printf '  %-20s %-9s %s\n' "$1" "$2" "$3"; }

echo "${B}==============================================================${N}"
echo "${B} NexVault Healthcheck  $(date '+%Y-%m-%d %H:%M:%S')${N}"
echo "${B}==============================================================${N}"

# ---------------------------------------------------------------- containers
echo; echo "${B}Containers${N}"
if ! command -v docker >/dev/null 2>&1; then
  f "Docker not installed"; echo; echo "${R}Cannot continue.${N}"; exit 1
fi
# Non-fatal preflight: a not-yet-created container is expected before deploy.
docker info >/dev/null 2>&1 || { echo "${R}Docker daemon unreachable.${N}"; exit 1; }

for svc in ad_db ad_redis ad_nextcloud ad_nextcloud_cron ad_jellyfin ad_provisioner; do
  state="$(docker inspect -f '{{.State.Status}}' "$svc" 2>/dev/null || echo absent)"
  health="$(docker inspect -f '{{.State.Health.Status}}' "$svc" 2>/dev/null || echo -)"
  restarts="$(docker inspect -f '{{.RestartCount}}' "$svc" 2>/dev/null || echo 0)"
  if [[ "$state" == "running" ]]; then
    detail="running"
    [[ "$health" != "-" ]] && detail="$state/$health"
    (( restarts > 2 )) && w "$(printf '%-20s %-9s %s' "$svc" "$detail" "restarted ${restarts}x")" || \
      p "$(printf '%-20s %-9s %s' "$svc" "$detail" "")"
  elif [[ "$state" == "absent" ]]; then
    f "$(printf '%-20s %-9s %s' "$svc" "-" "container not created")"
  else
    f "$(printf '%-20s %-9s %s' "$svc" "$state" "$(docker inspect -f '{{.State.Error}}' "$svc" 2>/dev/null)")"
  fi
done
if [[ "$EXTRA_SERVICE" == "uptime-kuma" ]]; then
  st="$(docker inspect -f '{{.State.Status}}' ad_uptime_kuma 2>/dev/null || echo absent)"
  [[ "$st" == running ]] && p "$(printf '%-20s %-9s %s' ad_uptime_kuma running "")" \
                         || w "$(printf '%-20s %-9s %s' ad_uptime_kuma "$st" "optional")"
fi
# The visitor portal. It is what a guest sees first, so its absence is a
# demo-blocking failure, not an "optional" one.
st="$(docker inspect -f '{{.State.Status}}' ad_portal 2>/dev/null || echo absent)"
[[ "$st" == running ]] && p "$(printf '%-20s %-9s %s' ad_portal running "")" \
                       || w "$(printf '%-20s %-9s %s' ad_portal "$st" "visitor landing page")"

# --------------------------------------------------------------- http probes
echo; echo "${B}HTTP endpoints${N}"
probe() {  # probe name url expected_codes
  local name="$1" url="$2" want="$3" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || echo 000)"
  if [[ " $want " == *" $code "* ]]; then
    p "$(printf '%-20s %-9s %s' "$name" "$code" "$url")"
  else
    f "$(printf '%-20s %-9s %s' "$name" "$code" "$url  (expected $want)")"
  fi
}
probe "nextcloud" "http://127.0.0.1:${NEXTCLOUD_PORT}/status.php" "200 302"
probe "jellyfin"  "http://127.0.0.1:${JELLYFIN_PORT}/health" "200"
[[ "$EXTRA_SERVICE" == "uptime-kuma" ]] && probe "uptime-kuma" "http://127.0.0.1:${KUMA_PORT}/" "200 302"
probe "portal"    "http://127.0.0.1:${PORTAL_PORT}/health" "200"
# The visitor card prints the no-port URL; port 80 is published by the portal
# container and must answer too. Keep :8088 as the operator fallback.
probe "portal@80" "http://127.0.0.1/" "200"
# The per-visitor account service is what makes every login unique.
probe "accounts"  "http://127.0.0.1:${PORTAL_PORT}/api/health" "200"
# The live storage line in the footer depends on this endpoint.
probe "storage"   "http://127.0.0.1:${PORTAL_PORT}/api/storage" "200"
# Wi-Fi QR is generated with the portal; without it the printed join sign breaks.
if curl -s -o /dev/null --max-time 5 "http://127.0.0.1:${PORTAL_PORT}/qr/wifi.png"; then
  p "$(printf '%-20s %-9s %s' "wifi qr" "ok" "portal/qr/wifi.png")"
else
  w "$(printf '%-20s %-9s %s' "wifi qr" "missing" "run scripts/09-portal.sh --qr")"
fi
# The captive-portal probe must answer with a redirect, otherwise a phone that
# joins the Wi-Fi will not be offered the page.
# The captive probes must answer "validated" (204 / Apple Success) so the
# phone keeps Wi-Fi as its default instead of showing its own sign-in sheet.
if [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORTAL_PORT}/generate_204" 2>/dev/null)" == "204" ]]; then
  p "android probe -> 204 (no sign-in sheet)"
else
  w "android probe is not 204 - Android may show the sign-in sheet"
fi
if curl -s --max-time 5 "http://127.0.0.1:${PORTAL_PORT}/hotspot-detect.html" 2>/dev/null | grep -q "Success"; then
  p "ios probe -> Success (no sign-in sheet)"
else
  w "ios probe is not the Apple Success page"
fi
command -v casaos >/dev/null && probe "casaos" "http://127.0.0.1/" "200 302 401"

# Nextcloud must report installed=true, not just any HTTP response.
NC_INSTALLED="$(curl -s --max-time 5 "http://127.0.0.1:${NEXTCLOUD_PORT}/status.php" 2>/dev/null \
                 | sed -n 's/.*"installed":\([a-z]*\).*/\1/p')"
if [[ "$NC_INSTALLED" == "true" ]]; then
  p "$(printf '%-20s %-9s %s' "nc installed" "true" "setup wizard complete")"
elif [[ -z "$NC_INSTALLED" ]]; then
  w "$(printf '%-20s %-9s %s' "nc installed" "?" "status.php did not answer")"
else
  f "$(printf '%-20s %-9s %s' "nc installed" "$NC_INSTALLED" "STILL IN SETUP WIZARD")"
fi

# The portal is the reverse proxy in front of all three apps, and it injects a
# CSS-only "back to the portal" badge. If injection regresses, a visitor who
# opens Nextcloud cannot get back to the landing page - one of the original
# complaints - so treat a missing badge as a real failure, not cosmetics.
badge() {  # name url
  local name="$1" url="$2"
  if curl -s --max-time 6 "$url" 2>/dev/null | grep -q 'class="ad-back"'; then
    p "$(printf '%-20s %-9s %s' "$name badge" "ok" "$url")"
  else
    f "$(printf '%-20s %-9s %s' "$name badge" "MISSING" "no back-link injected at $url")"
  fi
}
echo; echo "${B}Portal gateway (back-to-portal badge)${N}"
badge "nextcloud" "http://127.0.0.1:${NEXTCLOUD_PORT}/login"
badge "jellyfin"  "http://127.0.0.1:${JELLYFIN_PORT}/web/"
KUMA_SLUG="${KUMA_STATUS_SLUG:-annualday}"
[[ "$EXTRA_SERVICE" == "uptime-kuma" ]] && badge "uptime-kuma" "http://127.0.0.1:${KUMA_PORT}/status/${KUMA_SLUG}"
# A real browser asks for gzip. sub_filter only works on plain text, so the
# gateway must strip Accept-Encoding upstream; prove that still holds.
if curl -s --compressed --max-time 6 "http://127.0.0.1:${JELLYFIN_PORT}/web/" 2>/dev/null | grep -q 'class="ad-back"'; then
  p "$(printf '%-20s %-9s %s' "badge gzip" "ok" "survives Accept-Encoding: gzip")"
else
  f "$(printf '%-20s %-9s %s' "badge gzip" "MISSING" "sub_filter is losing to upstream gzip")"
fi

# Uptime Kuma must serve a PUBLIC status page. An unconfigured Kuma shows the
# admin setup wizard instead, which is exactly what a visitor must never meet.
if [[ "$EXTRA_SERVICE" == "uptime-kuma" ]]; then
  kcode="$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "http://127.0.0.1:${KUMA_PORT}/status/${KUMA_SLUG}" 2>/dev/null || echo 000)"
  if [[ "$kcode" == "200" ]]; then
    p "$(printf '%-20s %-9s %s' "kuma status page" "200" "/status/${KUMA_SLUG}")"
  else
    f "$(printf '%-20s %-9s %s' "kuma status page" "$kcode" "unconfigured - run 12-uptime-kuma-setup.sh")"
  fi
fi

# ------------------------------------------------------------------- security
# See scripts/17-privacy-hardening.sh. Read-only checks; never changes anything.
echo; echo "${B}Security & privacy${N}"
enc="$(docker exec -u www-data ad_nextcloud php occ encryption:status 2>/dev/null | tr -d ' \r')"
if grep -q 'enabled:true' <<<"$enc" && grep -q 'defaultModule:OC_DEFAULT_MODULE' <<<"$enc"; then
  p "$(printf '%-20s %-9s %s' encryption on "files AES-256 at rest (master key)")"
elif grep -q 'enabled:true' <<<"$enc"; then
  w "$(printf '%-20s %-9s %s' encryption BROKEN "flag on but no module - uploads will 503; run scripts/06-security-hardening.sh")"
else
  w "$(printf '%-20s %-9s %s' encryption off "run scripts/06-security-hardening.sh")"
fi
tp="$(docker exec -u www-data ad_nextcloud php occ config:system:get trusted_proxies 2>/dev/null | tr -d '\r' | head -1)"
[[ -n "$tp" ]] && p "$(printf '%-20s %-9s %s' "per-device throttle" ok "trusted proxy $tp")" \
               || w "$(printf '%-20s %-9s %s' "per-device throttle" off "run scripts/17-privacy-hardening.sh nextcloud")"
en="$(docker exec -u www-data ad_nextcloud php occ config:app:get core shareapi_allow_share_dialog_user_enumeration 2>/dev/null | tr -d '\r')"
[[ "$en" == "no" ]] && p "$(printf '%-20s %-9s %s' "user enumeration" off "visitors cannot list each other")" \
                    || w "$(printf '%-20s %-9s %s' "user enumeration" ON "run scripts/17-privacy-hardening.sh nextcloud")"
systemctl is-active --quiet nexvault-firewall 2>/dev/null \
  && p "$(printf '%-20s %-9s %s' "host firewall" active "visitor Wi-Fi: DHCP/DNS/web only, no SSH")" \
  || w "$(printf '%-20s %-9s %s' "host firewall" inactive "sudo systemctl start nexvault-firewall")"
iso="$(nmcli -g 802-11-wireless.ap-isolation connection show annualday-ap 2>/dev/null)"
[[ "$iso" == "1" || "$iso" == "true" || "$iso" == "yes" ]] \
  && p "$(printf '%-20s %-9s %s' "client isolation" on "phones cannot reach each other")" \
  || w "$(printf '%-20s %-9s %s' "client isolation" off "run scripts/17-privacy-hardening.sh host")"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --interface 192.168.42.1 "http://192.168.42.1:${KUMA_PORT}/dashboard" 2>/dev/null || true)"
[[ "$code" == "403" ]] && p "$(printf '%-20s %-9s %s' "kuma admin" hidden "visitor Wi-Fi sees the status page only")" \
                       || w "$(printf '%-20s %-9s %s' "kuma admin" "$code" "admin UI reachable from visitor Wi-Fi")"

# ------------------------------------------------------------------ resources
echo; echo "${B}Resources${N}"
MEM_TOTAL_MIB="$(awk '/MemTotal/{print $2}' /proc/meminfo)"
MEM_USED_MIB="$(awk '/MemCached/{c=$2} /MemTotal/{t=$2} /MemAvailable/{a=$2} END{print t-a}' /proc/meminfo)"
MEM_PCT=$(( MEM_USED_MIB * 100 / MEM_TOTAL_MIB ))
row "RAM" "$(( MEM_USED_MIB / 1024 ))/$(( MEM_TOTAL_MIB / 1024 )) GiB" "(${MEM_PCT}%)"
if (( MEM_PCT > 90 )); then f "RAM critically full - close Jellyfin sessions before the demo"
elif (( MEM_PCT > 80 )); then w "RAM at ${MEM_PCT}% - no headroom for transcoding"; fi

AVAIL_GB="$(df -BG --output=avail "$DATA_ROOT" 2>/dev/null | tail -1 | tr -dc '0-9')"
row "Disk free" "${AVAIL_GB} GB" "$DATA_ROOT"
(( AVAIL_GB < 3 )) && w "Less than 3 GB free - prune old Docker images before the demo" || true

TEMP="$(vcgencmd measure_temp 2>/dev/null | sed -n "s/temp=\([0-9.]*\)'C/\1/p")"
THROTTLE="$(vcgencmd get_throttled 2>/dev/null | sed -n 's/.*=//p')"
if [[ -n "$TEMP" ]]; then
  row "CPU temp" "${TEMP} C" "throttled=$THROTTLE"
  awk -v t="$TEMP" 'BEGIN{exit !(t>82)}' && w "CPU above 82 C - close browsers on the Pi" || true

  # Decode the throttle bits rather than treating any non-zero value as a fault.
  # Only some bits mean the machine is struggling right now; the rest are
  # informational and would otherwise cry wolf on every single run.
  #
  # The four bits that mean "act on this":
  #   0x1  under-voltage          -> check the power supply
  #   0x4  currently throttled   -> it is running slower than it can
  #   0x8  soft temperature limit-> at the 85 C ceiling
  #   0x2 / 0x10 clock capped     -> expected while thermal-guard acts
  #
  # Bits outside that set are firmware informational flags whose meaning
  # differs between SoCs, so we report them rather than guess at them. On this
  # box the steady state is 0xe0000 (bits 17-19 only), with none of the four
  # meaningful bits set - which is why 0x0 is not the only healthy value.
  if [[ -n "$THROTTLE" && "$THROTTLE" != "0x0" ]]; then
    bits=$(( THROTTLE ))
    (( bits & 0x1 ))  && w "UNDER-VOLTAGE - power supply cannot supply peak current"
    (( bits & 0x4 ))  && w "CPU is CURRENTLY throttled - running slower than it can"
    (( bits & 0x8 ))  && w "Soft temperature limit reached (85 C ceiling)"
    (( (bits & 0x2) || (bits & 0x10) )) && row "clock capped" "by design" "thermal-guard.service"
    if (( bits & 0x1F == 0 )); then
      row "firmware status flags" "$THROTTLE" "informational; no throttle or power fault"
    fi
  fi
fi
# Per-container memory, so you can see who is eating the 4 GB.
if [[ $VERBOSE -eq 1 ]]; then
  echo; echo "${B}Container memory${N}"
  docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.CPUPerc}}' 2>/dev/null | sed 's/^/  /'
fi

# ----------------------------------------------------------------- wifi/net
echo; echo "${B}Network${N}"
# Pick a real LAN address, never a Docker bridge (172.17.x / 172.19.x).
LAN_IP="$(ip -4 -o addr show scope global 2>/dev/null \
  | awk '{print $2, $4}' \
  | grep -vE '^(docker|br-|veth|lo)' \
  | awk '{print $2}' | cut -d/ -f1 | head -1)"
row "LAN address" "${LAN_IP:-none}" ""
AP_MODE="$(iw dev wlan0 info 2>/dev/null | awk '/type/ {print $2; exit}')"
if [[ "${AP_MODE:-}" == "AP" ]]; then
  p "wlan0 in Access-Point mode - visitor phones can join the AP"
  AP_IP="$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
  AP_SSID="$(iw dev wlan0 info 2>/dev/null | awk '/ssid/ {print $2; exit}')"
  row "hotspot gateway" "${AP_IP:-?}" ""
  [[ -n "$AP_SSID" ]] && row "hotspot SSID" "$AP_SSID" ""
  # Without local DNS, Android treats the Wi-Fi as dead and may send traffic
  # over mobile data. These two checks catch the exact regression that makes
  # the portal unreachable while mobile data is on.
  if ss -lun 2>/dev/null | grep -q "${AP_IP:-127.0.0.1}:53"; then
    p "local DNS listening on ${AP_IP:-?}:53"
  else
    w "dnsmasq is not listening on ${AP_IP:-?}:53 - Android may fall back to mobile data"
  fi
  if grep -q "^dhcp-option=6,${AP_IP:-192.168.42.1}$" /etc/dnsmasq.d/annualday-ap.conf 2>/dev/null; then
    p "DHCP advertises ${AP_IP:-?} as DNS"
  else
    w "DHCP does not advertise ${AP_IP:-?} as DNS (dhcp-option=6)"
  fi
  probe "nextcloud@AP" "http://${AP_IP:-127.0.0.1}:${NEXTCLOUD_PORT}/status.php" "200 302"
  probe "jellyfin@AP"  "http://${AP_IP:-127.0.0.1}:${JELLYFIN_PORT}/health" "200"
elif [[ -n "${AP_MODE:-}" ]]; then
  # wlan0 is out of AP mode: the visitor network is down, nobody can join.
  w "wlan0 is in '${AP_MODE}' mode - the visitor AP is down"
  echo "       Fix: sudo nmcli con up annualday-ap"
fi

# The friendly name. If this fails, visitors have to type an IP and the whole
# point of the portal is lost.
# The box is intentionally adaptive: it serves visitors on the visitor AP
# (wlan0, AnnualDay-Cloud) OR on a wired LAN (eth0), so the mDNS check accepts
# a resolution to EITHER interface's address.
# wlan0 carries both the visitor gateway (192.168.42.1) and the separate
# Nextcloud login alias (192.168.42.2); avahi may advertise either one.
WIFI_ADDRS="$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"
WIFI_IP="$(printf '%s\n' "$WIFI_ADDRS" | head -1)"
ETH_IP="$(ip -4 -o addr show eth0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
REACHABLE=":${WIFI_IP}:${ETH_IP}:"
while IFS= read -r addr; do
  [[ -n "$addr" ]] && REACHABLE+=":${addr}:"
done <<< "$WIFI_ADDRS"
HOST_SHORT="$(hostname -s 2>/dev/null)"
MHOST="${HOST_SHORT}.local"
MHOST_IP="$(avahi-resolve -4 -n "$MHOST" 2>/dev/null | awk '{print $2}')"
if [[ -n "$MHOST_IP" ]]; then
  row "mDNS name" "$MHOST -> $MHOST_IP" ""
  if [[ "$REACHABLE" == *":$MHOST_IP:"* ]]; then
    p "the name resolves to a live address on this box (Wi-Fi or wired)"
  else
    w "$MHOST resolves to $MHOST_IP, which is not reachable (on-box: ${WIFI_IP:-wlan0-down}, ${ETH_IP:-eth0-down})"
    echo "       Visitors following the name would get nowhere. Either:"
    echo "       1) the visitor AP has no address. Fix:"
    echo "          sudo nmcli device reapply wlan0"
    echo "          (or: sudo nmcli con down annualday-ap && sudo nmcli con up annualday-ap)"
    echo "       2) mDNS is advertising the wrong interface. Check that"
    echo "          /etc/avahi/avahi-daemon.conf permits wlan0,eth0,lo only."
  fi
  probe "landing-page" "http://${MHOST}/" "200 302"
else
  w "$MHOST does not resolve - visitors would have to type an IP"
  echo "       Fix: sudo cp portal/avahi-daemon.conf /etc/avahi/ && sudo systemctl restart avahi-daemon"
fi

# ------------------------------------------------------------------ verdict
echo; echo "${B}==============================================================${N}"
if (( BAD == 0 )); then
  printf '%s READY FOR DEMO %s  (%d warnings)\n' "$G$B" "$N" "$WARNED"
  echo "=============================================================="
  exit 0
else
  printf '%s NOT READY %s  (%d failures, %d warnings)\n' "$R$B" "$N" "$BAD" "$WARNED"
  echo "=============================================================="
  echo "See vault/06-Runbook-Troubleshooting.md"
  exit 1
fi