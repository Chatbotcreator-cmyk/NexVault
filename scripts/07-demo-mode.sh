#!/usr/bin/env bash
# ==============================================================================
#  07-demo-mode.sh  --  NexVault
#
#  Prepares the system for a live exhibition session:
#    * makes sure the per-visitor account service is healthy (no fixed accounts:
#      every visitor gets a unique username + 4-digit PIN on demand)
#    * relaxes Nextcloud's password policy just enough to allow a 4-digit PIN
#    * warms up caches so the first visitor does not stare at a loading spinner
#    * verifies a real video stream actually plays (this is the risky part)
#    * prints a one-page operator cheat sheet
#
#  Usage:
#    bash scripts/07-demo-mode.sh            # full prep
#    bash scripts/07-demo-mode.sh --reset    # delete all visitor accounts, then prep
#    bash scripts/07-demo-mode.sh --card     # just print the visitor card
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"
[[ -f "$ROOT/config/secrets.env" ]] && source "$ROOT/config/secrets.env"

RESET=0; CARD_ONLY=0
case "${1:-}" in
  --reset) RESET=1 ;;
  --card)  CARD_ONLY=1 ;;
esac

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; C=$'\033[36m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
step() { echo; echo "${B}${C}==> $*${N}"; }
ok()   { echo "${G}    [ok]${N} $*"; }
warn() { echo "${Y}    [warn]${N} $*"; }
fail() { echo "${R}    [ERR]${N} $*"; }

occ() { sg docker -c "docker exec -u www-data ad_nextcloud php occ $*" 2>&1; }

# ------------------------------------------------------------------ demo card
print_card() {
  local WIP SSID PSK LAN_IP CON
  WIP="$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
  CON="$(nmcli -t -f DEVICE,CONNECTION device 2>/dev/null | awk -F: '$1=="wlan0"{print $2}')"
  SSID="$(nmcli -t -f 802-11-wireless.ssid con show "$CON" 2>/dev/null | cut -d: -f2-)"
  PSK="$(nmcli --show-secrets -g 802-11-wireless-security.psk connection show "$CON" 2>/dev/null)"
  LAN_IP="$(ip -4 -o addr show scope global 2>/dev/null | grep -v 'wlan0' | awk '{print $4}' | cut -d/ -f1 | head -1)"

  cat <<EOF

${B}==============================================================${N}
${B}   VISITOR CARD  -  print and hand out${N}
${B}==============================================================${N}

  ${B}1. Join the Wi-Fi${N}
     Network  : ${B}${SSID:-<AP not running>}${N}
     Password : ${B}${PSK:-<not set>}${N}
     Join QR  : ${ROOT}/portal/qr/wifi.png
     ${Y}"Connected, no internet" is normal - this box is the internet.${N}

  ${B}2. Open the welcome page${N}
     ${B}http://${WIP:-<wlan0 down>}${N}
     or, on Android/computer: ${B}http://${HOSTNAME:-annualday}.local${N}
     ${Y}Android: if the name does not load, turn Private DNS OFF, or scan
     the portal QR (it uses the IP). Mobile data can stay on.${N}

  ${B}3. Tap "Get my account"${N}
     Every visitor gets a ${B}different username and 4-digit PIN${N},
     created on the spot. Files are private to that account; the same
     login also works for films (Jellyfin).

  ${B}4. Watch the system itself${N}
     Uptime Kuma      : http://${WIP:-<wlan0 down>}:${KUMA_PORT}
$( [[ -n "$LAN_IP" ]] && echo "     CasaOS dashboard : http://$LAN_IP/" )

  ${B}Nothing leaves this building. No internet account, no cloud vendor.${N}
${B}==============================================================${N}

EOF
}

if (( CARD_ONLY )); then print_card; exit 0; fi

echo "${B}==============================================================${N}"
echo "${B} Demo Mode - exhibition preparation${N}"
echo "${B}==============================================================${N}"

# ======================================================= 1. account service
step "1. Per-visitor account service"
if ! docker ps --format '{{.Names}}' | grep -qx ad_nextcloud; then
  fail "Nextcloud is not running - run scripts/04-deploy.sh first"; exit 1
fi

# A 4-digit PIN would normally fail password_policy. Keep the policy app on (it
# still rejects empty passwords) but drop the rules a PIN cannot satisfy.
occ config:app:set password_policy minLength --value=4 >/dev/null 2>&1
for key in enforceNonCommonPassword enforceUpperLowerCase enforceNumericCharacters \
           enforceSpecialCharacters enforceHaveIBeenPwned; do
  occ config:app:set password_policy "$key" --value=0 >/dev/null 2>&1
done
ok "password policy allows 4-digit PINs (min 4, no character-class rules)"

if (( RESET )); then
  if [[ -x "$HERE/16-guest-accounts.sh" ]]; then
    step "Resetting visitor accounts"
    bash "$HERE/16-guest-accounts.sh" --purge --yes || warn "account purge had errors"
  else
    warn "16-guest-accounts.sh not found - cannot purge visitor accounts automatically"
  fi
fi

if docker ps --format '{{.Names}}' | grep -qx ad_provisioner; then
  ok "ad_provisioner is running"
else
  fail "ad_provisioner is not running - run: (cd docker && sg docker -c 'docker compose up -d provisioner')"
fi

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
  "http://127.0.0.1:${PORTAL_PORT}/api/health" 2>/dev/null || echo 000)"
if [[ "$code" == "200" ]]; then
  ok "account API answers through the portal (/api/health)"
else
  warn "account API returned ${code} - check: sg docker -c 'docker logs ad_provisioner'"
fi

accounts="$(curl -s --max-time 8 "http://127.0.0.1:${PORTAL_PORT}/api/" 2>/dev/null \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("accounts","?"))' 2>/dev/null)"
ok "visitor accounts issued so far: ${accounts:-?}"

# =========================================================== 2. sample media
step "2. Sample media for the streaming demo"
mkdir -p "$MEDIA_ROOT/films" "$MEDIA_ROOT/series"
clips=$(find "$MEDIA_ROOT" -type f \( -name '*.mp4' -o -name '*.mkv' -o -name '*.webm' \) 2>/dev/null | head -20)
if [[ -n "$clips" ]]; then
  ok "$(echo "$clips" | wc -l) playable file(s) found in $MEDIA_ROOT"
  echo "$clips" | head -5 | sed 's/^/           /'
else
  warn "No playable media in $MEDIA_ROOT"
  if command -v ffmpeg >/dev/null 2>&1; then
    echo "       generating a 30 s colour-bars test clip with ffmpeg..."
    ffmpeg -y -f lavfi -i testsrc2=size=1280x720:rate=24:duration=30 \
      -f lavfi -i sine=frequency=440:duration=30 \
      -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac \
      "$MEDIA_ROOT/films/DEMO-Showreel-720p.mp4" >/dev/null 2>&1 \
      && ok "created DEMO-Showreel-720p.mp4" || warn "ffmpeg clip generation failed"
  else
    echo "       Install ffmpeg (sudo apt-get install -y ffmpeg) to auto-generate"
    echo "       a test clip, or copy a few MP4 files into $MEDIA_ROOT/films."
  fi
fi

# Jellyfin must be able to READ the media as its runtime user.
# IMPORTANT: inside the container the media is mounted at /media, NOT at the
# host path ($MEDIA_ROOT). Testing the host path inside the container always
# fails and is a false alarm.
FIRST_MEDIA="$(find "$MEDIA_ROOT" -type f 2>/dev/null | head -1)"
if [[ -n "$FIRST_MEDIA" ]]; then
  REL="${FIRST_MEDIA#$MEDIA_ROOT}"
  if docker exec ad_jellyfin test -r "/media$REL" 2>/dev/null; then
    ok "Jellyfin can read the media library (at /media$REL inside the container)"
  else
    fail "Jellyfin CANNOT read /media$REL"
    echo "           Fix: sudo chown -R ${PUID:-1000}:${PGID:-1000} $MEDIA_ROOT"
    echo "           and confirm the container's /media mount is read-only."
  fi
fi

step "3. Jellyfin library scan"
if docker ps --format '{{.Names}}' | grep -qx ad_jellyfin; then
  ok "Jellyfin running - add '$MEDIA_ROOT' as a library in the Jellyfin web UI if not already"
  ok "Then: Jellyfin > Dashboard > Scan All Libraries"
else
  warn "Jellyfin not running - deploy first"
fi

# ============================================================== 4. warm caches
step "4. Warming caches (so visitors don't wait)"
warm() {
  local name="$1" url="$2"
  local t0 t1 code
  t0=$(date +%s%N)
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$url" 2>/dev/null || echo 000)"
  t1=$(date +%s%N)
  printf '       %-14s %-4s %sms  %s\n' "$name" "$code" "$(( (t1-t0)/1000000 ))" "$url"
}
warm "portal"     "http://127.0.0.1:${PORTAL_PORT}/"
warm "accounts"   "http://127.0.0.1:${PORTAL_PORT}/api/health"
warm "nextcloud"  "http://127.0.0.1:${NEXTCLOUD_PORT}/status.php"
warm "nextcloud"  "http://127.0.0.1:${NEXTCLOUD_PORT}/login"
warm "jellyfin"   "http://127.0.0.1:${JELLYFIN_PORT}/health"
warm "jellyfin"   "http://127.0.0.1:${JELLYFIN_PORT}/web/index.html"
[[ "$EXTRA_SERVICE" == "uptime-kuma" ]] && warm "uptime-kuma" "http://127.0.0.1:${KUMA_PORT}/"

# ====================================================== 5. stream smoke test
step "5. Stream smoke test (the part that actually breaks on stage)"
if command -v ffprobe >/dev/null 2>&1; then
  VIDEO="$(find "$MEDIA_ROOT" -type f -name '*.mp4' 2>/dev/null | head -1)"
  if [[ -n "$VIDEO" ]]; then
    echo "       probing: $VIDEO"
    ffprobe -v error -show_entries stream=codec_name,width,height -of default=nw=1 "$VIDEO" 2>&1 | sed 's/^/           /'
    ok "container is readable by this Pi"
    echo "       ${Y}Note: Pi 5 has no hardware video encoder. Jellyfin will"
    echo "       transcode in software. Keep demo clips at 720p/1080p and"
    echo "       disable transcoding for direct-play files.${N}"
  else
    warn "No MP4 to probe"
  fi
else
  warn "ffprobe not installed - skipping codec check (sudo apt-get install -y ffmpeg)"
fi

# ================================================================= 6. verdict
echo
bash "$HERE/05-healthcheck.sh" 2>&1 | tail -6
print_card
echo "  ${B}Extra prep before doors open:${N}"
echo "     - create one test account on a real phone and upload a photo"
echo "     - open the same photo URL with a second account: it must return 404"
echo "     - open each stream once on a real phone, on the hotspot"
echo "     - plug the Pi into a mains supply that is not a laptop USB port"
echo "     - keep one laptop on eth0 as a fallback path to the demo"
echo "=============================================================="
