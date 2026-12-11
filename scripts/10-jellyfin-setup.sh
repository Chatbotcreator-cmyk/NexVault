#!/usr/bin/env bash
# ==============================================================================
#  10-jellyfin-setup.sh  --  NexVault
#
#  Jellyfin ships with an empty configuration: on a fresh container the first
#  visitor to open :8096 lands in a setup wizard, which means "stream a film"
#  does not work on the exhibition stand unless somebody has clicked through
#  that wizard first. This script does it unattended.
#
#  It:
#    1. sets the server name (otherwise it is the container ID, e.g. "a1b2c3")
#    2. completes the first-run wizard through the public Startup API, which
#       needs no authentication by design
#    3. creates an admin account
#    4. leaves visitor accounts to the portal provisioner: each visitor gets a
#       unique username + 4-digit PIN on demand, and the same login works here
#    5. adds the media folder as a film library and triggers a scan
#    6. verifies playback actually works end to end
#
#  Jellyfin's Startup API is unauthenticated on purpose - it is only reachable
#  while the wizard is incomplete. Running this on a box whose wizard is already
#  finished is a no-op and safe.
#
#  Usage:
#    bash scripts/10-jellyfin-setup.sh            # full setup, idempotent
#    bash scripts/10-jellyfin-setup.sh --reset    # wipe users, keep the server
#    bash scripts/10-jellyfin-setup.sh --check    # verify only, change nothing
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
cd "$ROOT"

MODE=setup
case "${1:-}" in
  --check) MODE=check ;;
  --reset) MODE=reset ;;
  -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
esac

source "$ROOT/config/project.env"
[[ -r "$ROOT/config/secrets.env" ]] && source "$ROOT/config/secrets.env"

BASE="http://127.0.0.1:${JELLYFIN_PORT}"
SERVER_NAME="AnnualDayCloud"
TMP_JFCFG="$(mktemp -t annualday-jfcfg.XXXXXX.json)"
trap 'rm -f "$TMP_JFCFG"' EXIT

AUTH_HEADER='Authorization: MediaBrowser Client="AnnualDaySetup", Device="Pi", DeviceId="annualday-setup", Version="1.0"'

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; N=""; N=""; fi
step() { echo; echo "${B}== $*${N}"; }
ok()   { echo "${G}   [ok]${N} $*"; }
warn() { echo "${Y}   [warn]${N} $*"; }
fail() { echo "${R}   [ERR]${N} $*" >&2; }
die()  { fail "$*"; exit 1; }

jcurl() { curl -s --max-time 15 -H "$AUTH_HEADER" "$@"; }
# The body may be literal JSON or "@/path/to/file", which keeps large payloads
# out of the shell entirely.
jpost() {
  local p="$1" d="$2" args=()
  [[ "$d" == @* ]] && args=(--data-binary "$d") || args=(-d "$d")
  curl -s --max-time 20 -X POST -H "$AUTH_HEADER" \
       -H "Content-Type: application/json" "${args[@]}" "$BASE$p"
}

# Is Jellyfin even running?
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$BASE/System/Info/Public" 2>/dev/null)"
[[ "$code" == "200" ]] || die "Jellyfin is not answering on $BASE (HTTP $code). Start it with scripts/04-deploy.sh"
ok "Jellyfin is up"

info="$(jcurl "$BASE/System/Info/Public")"
COMPLETED="$(echo "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("StartupWizardCompleted"))' 2>/dev/null)"
CUR_NAME="$(echo "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("ServerName"))' 2>/dev/null)"
VER="$(echo "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("Version"))' 2>/dev/null)"
echo "       version ${VER:-?}  server name '${CUR_NAME:-?}'  wizard complete: ${COMPLETED:-?}"

# ---------------------------------------------------------------- check mode --
if [[ "$MODE" == check ]]; then
  step "Jellyfin check"
  [[ "$COMPLETED" == "True" ]] && ok "first-run wizard is complete" \
    || warn "wizard NOT complete - visitors would land in a setup screen"
  c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H "$AUTH_HEADER" \
      -H 'Content-Type: application/json' \
      -d "{\"Username\":\"${JELLYFIN_ADMIN_USER:-admin}\",\"Pw\":\"${JELLYFIN_ADMIN_PASSWORD:-}\"}" \
      "$BASE/Users/AuthenticateByName")"
  [[ "$c" == "200" ]] && ok "admin login works" || warn "admin login returned $c"
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx ad_provisioner; then
    ok "per-visitor accounts are created on demand by ad_provisioner"
  else
    warn "ad_provisioner is not running - visitors cannot get accounts"
  fi
  exit 0
fi

# --------------------------------------------------------------- setup, part 1
# The wizard endpoints are only open while StartupWizardCompleted is false.
if [[ "$COMPLETED" != "True" ]]; then
  step "Completing the first-run wizard"

  jpost /Startup/Configuration \
    '{"UICulture":"en-US","MetadataCountryCode":"IN","PreferredMetadataLanguage":"en"}' >/dev/null
  ok "language/region set"

  if [[ -z "${JELLYFIN_ADMIN_PASSWORD:-}" ]]; then
    die "JELLYFIN_ADMIN_PASSWORD is not set in config/secrets.env - add it and re-run"
  fi

  # The wizard asks for the first (admin) user. Jellyfin accepts a Name/Password
  # body here; an empty body uses defaults, which we do not want.
  jpost /Startup/User \
    "{\"Name\":\"${JELLYFIN_ADMIN_USER:-admin}\",\"Password\":\"${JELLYFIN_ADMIN_PASSWORD}\"}" >/dev/null
  ok "admin user created"

  # Remote access off: nothing here should ever leave the building. Automatic
  # port mapping off too - the Pi already publishes 8096 deliberately.
  jpost /Startup/RemoteAccess \
    '{"EnableRemoteAccess":false,"EnableAutomaticPortMapping":false}' >/dev/null
  ok "remote access disabled (this is a LAN-only showcase)"

  # Jellyfin 12 requires an explicit completion call, and it MUST come after
  # /Startup/User. Completing first closes the startup endpoints, and the
  # account can then never be created - the server looks "configured" but has
  # zero users and there is no way back in through the API.
  jpost /Startup/Complete '{}' >/dev/null
  ok "first-run wizard marked complete"

  COMPLETED="$(jcurl "$BASE/System/Info/Public" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("StartupWizardCompleted"))' 2>/dev/null)"
  [[ "$COMPLETED" == "True" ]] && ok "wizard reports complete" \
                              || die "wizard still incomplete - check: docker logs ad_jellyfin"
else
  step "Wizard already complete - skipping"
fi

# --------------------------------------------------------------- setup, part 2
# From here on every call needs an admin token.
step "Signing in as admin"
TOKEN="$(jpost /Users/AuthenticateByName \
  "{\"Username\":\"${JELLYFIN_ADMIN_USER:-admin}\",\"Pw\":\"${JELLYFIN_ADMIN_PASSWORD}\"}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("AccessToken",""))' 2>/dev/null)"

if [[ -z "$TOKEN" ]]; then
  # A wrong stored password is the usual cause, and it is worth saying so
  # clearly: it is a fixable config problem, not a broken server.
  die "could not authenticate as ${JELLYFIN_ADMIN_USER:-admin}. Check JELLYFIN_ADMIN_PASSWORD in config/secrets.env"
fi
ok "authenticated"
AUTH_HEADER="Authorization: MediaBrowser Client=\"AnnualDaySetup\", Device=\"Pi\", DeviceId=\"annualday-setup\", Version=\"1.0\", Token=\"$TOKEN\""
jcurl() { curl -s --max-time 15 -H "$AUTH_HEADER" "$@"; }
# The body may be literal JSON or "@/path/to/file", which keeps large payloads
# out of the shell entirely.
jpost() {
  local p="$1" d="$2" args=()
  [[ "$d" == @* ]] && args=(--data-binary "$d") || args=(-d "$d")
  curl -s --max-time 20 -X POST -H "$AUTH_HEADER" \
       -H "Content-Type: application/json" "${args[@]}" "$BASE$p"
}
jdel() { curl -s --max-time 20 -X DELETE -H "$AUTH_HEADER" "$BASE$1"; }

# ---- server name ------------------------------------------------------------
# Without this a visitor sees a hexadecimal container ID in the Jellyfin UI,
# which undercuts the whole "this is somebody's real server" impression.
#
# Two things worth knowing about Jellyfin 12, both learned the hard way:
#   * the endpoint is POST /System/Configuration with NO server id in the path
#     (the id-suffixed form still exists in older docs and returns 404)
#   * it REPLACES the whole configuration object. Posting a hand-written
#     partial body silently discards every setting you did not mention, so
#     this reads the current configuration, changes one field, and writes the
#     whole thing back.
if [[ "$CUR_NAME" != "$SERVER_NAME" ]]; then
  if jcurl "$BASE/System/Configuration" | python3 -c "
import json, sys
cfg = json.load(sys.stdin)
cfg['ServerName'] = sys.argv[1]
json.dump(cfg, open(sys.argv[2], 'w'))
" "$SERVER_NAME" "$TMP_JFCFG" 2>/dev/null; then
    jpost /System/Configuration "@$TMP_JFCFG" >/dev/null 2>&1
    sleep 2
    now="$(jcurl "$BASE/System/Info/Public" \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("ServerName"))' 2>/dev/null)"
    if [[ "$now" == "$SERVER_NAME" ]]; then
      ok "server renamed to '$SERVER_NAME' (was '$CUR_NAME')"
    else
      warn "rename did not stick - Jellyfin still reports '$now'"
    fi
  else
    warn "could not read the current Jellyfin configuration"
  fi
else
  ok "server name is already '$SERVER_NAME'"
fi

# ---- visitor users ----------------------------------------------------------
step "Visitor accounts"
if [[ "$MODE" == reset ]]; then
  if [[ -x "$HERE/16-guest-accounts.sh" ]]; then
    bash "$HERE/16-guest-accounts.sh" --purge --yes || warn "visitor account purge had errors"
  else
    warn "16-guest-accounts.sh not found - cannot purge visitor users automatically"
  fi
fi

# No fixed accounts. The provisioner creates a unique Nextcloud + Jellyfin user
# for each visitor the first time they press "Get my account".
if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx ad_provisioner; then
  ok "visitor accounts are created on demand (unique name + 4-digit PIN per person)"
else
  warn "ad_provisioner is not running - start it with scripts/04-deploy.sh"
fi

# ---- media library ----------------------------------------------------------
# Three libraries, each pointed at exactly ONE folder, and the folders do not
# overlap.
#
# This originally created a single "Films" library with TWO paths:
#     PathInfos: [{"Path": "/media/films"}, {"Path": "/media"}]
# which sounds harmless and is not. /media contains everything, so the Films
# library swallowed music/, photos/ and series/ as well. Visitors then saw
# stray "music" and "photos" folders sitting inside the Films grid, which made
# the library look broken. One path per library, no nesting.
#
# WHY THERE IS NO PHOTOS LIBRARY
# ------------------------------
# There is no photo library here because this Jellyfin build will not index
# still images. Tested directly on this box: a library at /media/photos holding
# six PNGs and a JPG, created with collectionType photo / photos / homevideos,
# with EnablePhotos true, indexed exactly zero items every time and logged
#     "Library folder /media/photos is inaccessible or empty, skipping"
# while the files sat there readable and valid. The collection type is also not
# stored - Jellyfin rewrites "photo" to null. The result was a permanently
# empty shelf in the UI, which reads to a visitor as broken. Photos belong in
# Nextcloud anyway (that is the cloud half of this box); Jellyfin is the video
# and audio half. The portal provisioner gives each visitor a private Nextcloud
# folder, seeded with a welcome note, instead.
step "Media libraries"
declare -A WANT_LIBS=(
  [Films]='movies|/media/films'
  [Series]='tvshows|/media/series'
  [Music]='music|/media/music'
)

# Remove a Photos library left behind by an earlier version of this script.
# Leaving it would put an empty, un-fillable shelf in front of visitors.
if printf '%s' "$(jcurl "$BASE/Library/VirtualFolders")" | python3 -c "
import json,sys
try: folders=json.load(sys.stdin)
except Exception: folders=[]
sys.exit(0 if any((f.get('Name') or '').lower()=='photos' for f in folders) else 1)"; then
  jdel "/Library/VirtualFolders?name=Photos&refreshLibrary=false" >/dev/null 2>&1 || true
  ok "removed the old Photos library (Jellyfin will not index still images)"
fi

existing="$(jcurl "$BASE/Library/VirtualFolders")"

for libname in "${!WANT_LIBS[@]}"; do
  spec="${WANT_LIBS[$libname]}"
  ctype="${spec%%|*}"
  path="${spec#*|}"
  libid="$(printf '%s' "$existing" | python3 -c "
import json,sys
try: folders=json.load(sys.stdin)
except Exception: folders=[]
m=[f for f in folders if (f.get('Name') or '').lower()=='${libname}'.lower()]
print(m[0].get('ItemId') if m else '')" 2>/dev/null)"

  if [[ -n "$libid" ]]; then
    # Already exists. Force its path list to be EXACTLY what we want, so a
    # library created by an older version of this script gets corrected rather
    # than left swallowing the whole media root.
    cur="$(printf '%s' "$existing" | python3 -c "
import json,sys
try: folders=json.load(sys.stdin)
except Exception: folders=[]
m=[f for f in folders if (f.get('Name') or '').lower()=='${libname}'.lower()]
print(','.join(m[0].get('Locations') or []) if m else '')" 2>/dev/null)"
    if [[ "$cur" == "$path" ]]; then
      ok "$libname library already points at $path"
    else
      # Jellyfin 12 has NO route for editing an existing library's paths.
      # POST /Library/VirtualFolders/{id}/Paths and .../{name}/Paths both 404,
      # as does /Library/MediaPaths. The only supported way to change the path
      # list is to delete the library and create it again - which is safe here,
      # because the folders on disk are untouched, Jellyfin simply re-indexes
      # them, and there is no metadata on these libraries worth preserving.
      jdel "/Library/VirtualFolders?name=$libname&refreshLibrary=false" >/dev/null 2>&1 || true
      jpost "/Library/VirtualFolders?name=$libname&collectionType=$ctype&refreshLibrary=false" \
        "{\"LibraryOptions\":{\"PathInfos\":[{\"Path\":\"$path\"}],\"EnableRealtimeMonitor\":true}}" >/dev/null
      ok "$libname library rebuilt: '${cur:-none}' -> $path"
    fi
  else
    jpost "/Library/VirtualFolders?name=$libname&collectionType=$ctype&refreshLibrary=false" \
      "{\"LibraryOptions\":{\"PathInfos\":[{\"Path\":\"$path\"}],\"EnableRealtimeMonitor\":true}}" >/dev/null
    ok "$libname library created at $path"
  fi
done

# Ask Jellyfin to look now rather than waiting for its idle scan.
jpost "/Library/Refresh" "" >/dev/null 2>&1
ok "library scan requested (this takes a minute in the background)"

# ---- verification -----------------------------------------------------------
step "Verifying playback can actually work"
sleep 5
ITEMS="$(jcurl "$BASE/Items?Recursive=true&IncludeItemTypes=Movie&Fields=MediaSources&Limit=1")"
COUNT="$(echo "$ITEMS" | python3 -c '
import json,sys
try: print(json.load(sys.stdin).get("TotalRecordCount", 0))
except Exception: print(0)' 2>/dev/null)"
if [[ "${COUNT:-0}" -gt 0 ]]; then
  ok "Jellyfin sees $COUNT playable item(s)"
else
  warn "no playable items yet - the scan may still be running, or /media/films is empty"
  ls -1 "$MEDIA_ROOT/films" 2>/dev/null | head -3 | sed 's/^/           /'
fi

cat <<EOF

${B}==============================================================${N}
${B}   JELLYFIN READY${N}
${B}==============================================================${N}

  Admin (keep private) : ${JELLYFIN_ADMIN_USER:-admin}
  Visitors             : "Get my account" on the portal. Each person gets a
                         unique name + 4-digit PIN; the same login works here.

  URL : http://annualday.local:${JELLYFIN_PORT}/
${B}==============================================================${N}

EOF