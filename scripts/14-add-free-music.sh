#!/usr/bin/env bash
# ==============================================================================
#  14-add-free-music.sh  --  NexVault
#
#  Fills the Jellyfin Music library with songs that are genuinely legal to
#  play and stream for free:
#
#    * Free Music Archive charts (items freemusiccharts.songs20NN) - curated
#      "top 40" compilations of CC-licensed songs by real artists.
#    * The Atypical Quartet - Welcome To Saxophone City (a CC album).
#
#  Sources are Internet Archive items; identifiers and file names below were
#  verified against archive.org's metadata API. Kept deliberately SMALL (about
#  330 MB total) so the Pi's disk stays comfortable - this box also carries the
#  film pack, Nextcloud uploads and the nightly backup.
#
#  Modes
#  -----
#    (default)   download the curated songs into $MEDIA_ROOT/music/
#    --list      print what would be fetched, touching nothing
#    --retag     group each album in Jellyfin (set Album/track tags, keep the
#                original artist + title tags). Run after a fresh download.
#    --scan      only trigger a Jellyfin library rescan
#    -h | --help this message
#
#  Idempotent + resumable, like the film script. Not recorded in
#  .demo-library, so `scripts/11-demo-library.sh --clean` leaves it alone.
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
cd "$ROOT"

source "$ROOT/config/project.env"
MEDIA_ROOT="${MEDIA_ROOT:-$ROOT/media}"

say()  { printf '   %s\n' "$*"; }
ok()   { printf '  \033[32m[ok]\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }
head2(){ printf '\n== %s\n' "$*"; }

# ------------------------------------------------------------------------------
# The catalogue.
#
# Charts:  album name | archive.org item | track file names (8 each, hand-picked)
# The track artist/title is split from the file name by the music parser below.
# ------------------------------------------------------------------------------
CHART="Free Music Charts"
declare -A CHART_ITEM=(
  ["2011"]="freemusiccharts.songs2011"
  ["2010"]="freemusiccharts.songs2010"
  ["2008"]="freemusiccharts.songs2008"
)
CHART_2011=(
  "2011-01-RU.ARE-Halo.mp3"
  "2011-02-halfPastSun-hereIGo.mp3"
  "2011-03-berlinWallLovers-rockinInOrleenz.mp3"
  "2011-04-lugolsIodine-everythingFallsInPlace.mp3"
  "2011-05-niceWingsIcarus-thoseWhoBuiltThePyramids.mp3"
  "2011-06-theSunshineFactory-dontFallAsleep.mp3"
  "2011-09-unwoman-theCityfirecracker.mp3"
  "2011-12-winterSeverityIndex-theWiser.mp3"
)
CHART_2010=(
  "2010-01-Jamie-Rumley-Fade-Away.mp3"
  "2010-02-Emerald_Park-Obscured_by_Lies.mp3"
  "2010-03-botanyBay-takeCover.mp3"
  "2010-04-peibol-viajesAlFinDeLaNoche.mp3"
  "2010-05-theWars-sequence.mp3"
  "2010-07-flyafter-makeMeSleep.mp3"
  "2010-09-soulstatedub-peaceOfMind.mp3"
  "2010-12-Pinkle-Fractals.mp3"
)
CHART_2008=(
  "2008-07-arctic-someoneturning.mp3"
  "2008-07-lucrecia-likebeinghome.mp3"
  "2008-08-unfactory-change_the_fairy_tale.mp3"
  "2008-09-Brad_Sucks-Total_Breakdown.mp3"
  "2008-10-shino-still_me.mp3"
  "2008-11-moonrise-blackest-blue.mp3"
  "2008-12-keyboard_rebel-My_Lordship.mp3"
  "2008-12-sturmreaktor-fallout.mp3"
)

# The Atypical Quartet - Welcome To Saxophone City (CC album, 6 tracks)
SAX_ITEM="WelcomeToSaxophoneCity"
SAX_ALBUM="The Atypical Quartet - Welcome To Saxophone City"
SAX_ARTIST="The Atypical Quartet"
SAX_TRACKS=(
  "01_TheVideoClient.mp3|01 - The Video Client"
  "02_Funny Farm Talent Show.mp3|02 - Funny Farm Talent Show"
  "03_MaimStreetUSA.mp3|03 - Maim Street USA"
  "04_TheTelemarketOf Forever.mp3|04 - The Telemarket Of Forever"
  "05_SikhsWithCellPhones.mp3|05 - Sikhs With Cell Phones"
  "06_BeKindRewind.mp3|06 - Be Kind Rewind"
)

command -v curl    >/dev/null || die "curl missing"
command -v python3 >/dev/null || die "python3 missing"

mode="music"
case "${1:-}" in
  --list) mode="list" ;;
  --retag) mode="retag" ;;
  --scan) mode="scan" ;;
  -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
  "") mode="music" ;;
  *) die "unknown option: $1" ;;
esac

if [[ "$mode" == "scan" ]]; then
  bash "$ROOT/scripts/11-demo-library.sh" --scan
  exit 0
fi

chart_tracks() {  # $1 = year ; prints the array contents
  case "$1" in
    2011) printf '%s\n' "${CHART_2011[@]}" ;;
    2010) printf '%s\n' "${CHART_2010[@]}" ;;
    2008) printf '%s\n' "${CHART_2008[@]}" ;;
  esac
}

list_manifest() {
  head2 "Music catalogue ($ROOT scripts/14-add-free-music.sh)"
  local year n; local total=0
  for year in 2011 2010 2008; do
    n="$(chart_tracks "$year" | grep -c .)"
    printf '   %-44s  %2d songs   %s\n' "$CHART $year" "$n" "${CHART_ITEM[$year]}"
    total=$((total + n))
  done
  printf '   %-44s  %2d songs   %s\n' "$SAX_ALBUM" "${#SAX_TRACKS[@]}" "$SAX_ITEM"
  total=$((total + ${#SAX_TRACKS[@]}))
  say "$total songs, roughly 330 MB - small by design"
  say "download:  bash scripts/14-add-free-music.sh"
}

# fetch <url> <local> <label> ; resumable, atomic on success (shared with films)
fetch() {
  local url="$1" local="$2" label="$3"
  local part ps cl
  [[ -s "$local" ]] && { say "skip  $label"; return 0; }
  mkdir -p "$(dirname "$local")"
  part="$local.part"
  printf '  get   %-52s' "$label"
  if curl -fsSL --retry 4 --retry-delay 3 -C - -o "$part" "$url" 2>/dev/null; then
    mv -f "$part" "$local"
    say "done  $(du -h "$local" | cut -f1)"
    return 0
  fi
  cl="$(curl -sIL --max-time 20 "$url" 2>/dev/null | grep -i '^content-length:' | tail -1 | tr -d '\r' | awk '{print $2}')"
  ps="$(stat -c %s "$part" 2>/dev/null || echo 0)"
  if [[ -n "$cl" && "$ps" -ge $(( cl - 1024 )) ]]; then
    mv -f "$part" "$local"
    say "done  (part was complete) $(du -h "$local" | cut -f1)"
    return 0
  fi
  say "FAILED - re-run to resume"
  return 1
}

enc() { python3 - "$1" <<'PY'
import sys
from urllib.parse import quote
print(quote(sys.argv[1]))
PY
}

fetch_cover() {  # <item> <album dir>
  local item="$1" dir="$2"
  mkdir -p "$dir"
  if [[ -f "$dir/folder.jpg" ]]; then say "skip  album art ($(basename "$dir"))"; return 0; fi
  printf '  get   %-52s' "album art - $(basename "$dir")"
  if curl -fsSL --max-time 30 -o "$dir/folder.jpg" "https://archive.org/services/img/$item"; then
    say "done  $(du -h "$dir/folder.jpg" | cut -f1)"
  else
    say "no art (harmless)"
  fi
}

retag() {
  # Group each download into one Jellyfin album per year (or the one sax album).
  # The MP3s carry their own real artist + title tags from the artists who made
  # them, so those are left alone - we only set the album/album-artist and a
  # clean track number so the Music tab shows tidy albums instead of a wall of
  # one-track "albums".
  if ! python3 -c 'import mutagen' >/dev/null 2>&1; then
    warn "python mutagen is missing; skipping retag"
    return 1
  fi
  head2 "Grouping albums (mutagen)"
  python3 - "$MEDIA_ROOT/music" <<'PY'
import os, re, sys
from mutagen.id3 import ID3, TALB, TRCK, TPE2

root = sys.argv[1]
chart = re.compile(r"^Free Music Charts (\d{4})$")
sax_dir = "The Atypical Quartet - Welcome To Saxophone City"
done = 0
for folder in sorted(os.listdir(root)):
    d = os.path.join(root, folder)
    if not os.path.isdir(d):
        continue
    m = chart.match(folder)
    sax = (folder == sax_dir)
    files = sorted(f for f in os.listdir(d) if f.lower().endswith(".mp3"))
    for i, f in enumerate(files, 1):
        path = os.path.join(d, f)
        try:
            tags = ID3(path)
        except Exception:
            tags = ID3()
        if m:
            tags.add(TALB(encoding=3, text=[f"Free Music Charts {m.group(1)}"]))
            tags.add(TPE2(encoding=3, text=["Free Music Archive"]))
        elif sax:
            tags.add(TALB(encoding=3, text=["Welcome To Saxophone City"]))
            tags.add(TPE2(encoding=3, text=["The Atypical Quartet"]))
        tags.add(TRCK(encoding=3, text=[str(i)]))
        tags.save(path)
        done += 1
print(f"  retagged {done} track(s)")
PY

  # Jellyfin caches the tags it imported at scan time; a plain library rescan
  # will NOT re-read changed tags. Force a full per-item refresh so the albums
  # re-group immediately. (Same auth trick as scripts/11-demo-library.sh.)
  local user pw base tok usrid resp
  user="$(grep -m1 '^NEXTCLOUD_ADMIN_USER=' "$ROOT/config/secrets.env" | cut -d= -f2- | tr -d '"' || true)"
  pw="$(grep -m1 '^JELLYFIN_ADMIN_PASSWORD=' "$ROOT/config/secrets.env" | cut -d= -f2- | tr -d '"' || true)"
  base='MediaBrowser Client="AnnualDayMusic", Device="Pi", DeviceId="annualday-music", Version="1.0"'
  resp="$(curl -s --max-time 20 -X POST -H "Authorization: $base" -H 'Content-Type: application/json' \
    -d "{\"Username\":\"$user\",\"Pw\":\"$pw\"}" \
    http://127.0.0.1:${JELLYFIN_PORT:-8096}/Users/AuthenticateByName)"
  tok="$(printf '%s' "$resp" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("AccessToken",""))' 2>/dev/null || true)"
  usrid="$(printf '%s' "$resp" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("User",{}).get("Id",""))' 2>/dev/null || true)"
  if [[ -z "$tok" || -z "$usrid" ]]; then
    warn "could not authenticate to Jellyfin - run --scan later instead"
    return 1
  fi
  export JF_HOST="http://127.0.0.1:${JELLYFIN_PORT:-8096}" JF_TOKEN="$tok" JF_USER="$usrid"
  head2 "Forcing feed tag refresh (per-item FullRefresh)"
  curl -s "$JF_HOST/Users/$usrid/Items?IncludeItemTypes=Audio&Recursive=true&Limit=100&Fields=Id" \
    -H "Authorization: MediaBrowser Token=\"$tok\"" > /tmp/opencode/jf-audio-ids.json 2>/dev/null || true
  python3 - <<'PY'
import json, os, subprocess
tok = os.environ["JF_TOKEN"]; host = os.environ["JF_HOST"]
try:
    d = json.load(open("/tmp/opencode/jf-audio-ids.json"))
except OSError:
    d = {}
for it in d.get("Items", []):
    url = (f"{host}/Items/{it['Id']}/Refresh"
           "?MetadataRefreshMode=FullRefresh&ImageRefreshMode=FullRefresh&ReplaceAllMetadata=true&ReplaceAllImages=true")
    subprocess.run(["curl","-s","-o","/dev/null","-w","%{http_code}","-X","POST",url,
                    "-H", f'Authorization: MediaBrowser Token="{tok}"'], capture_output=True)
print(f"  refreshed {len(d.get('Items', []))} audio item(s)")
PY
  say "albums re-group within about a minute"
}

# ---------------------------------------------------------------------- modes
if [[ "$mode" == "list" ]]; then list_manifest; exit 0; fi
if [[ "$mode" == "retag" ]]; then retag; exit 0; fi

mkdir -p "$MEDIA_ROOT/music"
# --------------------------------------------------------- the chart compilations
for year in 2011 2010 2008; do
  item="${CHART_ITEM[$year]}"
  dir="$MEDIA_ROOT/music/$CHART $year"
  head2 "$CHART $year"
  fetch_cover "$item" "$dir"
  tracks=()
  mapfile -t tracks < <(chart_tracks "$year")
  n=0
  for remote in "${tracks[@]}"; do
    [[ -n "$remote" ]] || continue
    n=$((n+1))
    # Example: 2011-02-halfPastSun-hereIGo.mp3  ->  artist=halfPastSun title=hereIGo
    artist="$(printf '%s' "${remote#????-??-}" | cut -d- -f1 | tr '_' ' ')"
    title="$(printf '%s' "${remote#????-??-}" | sed 's/^[^-]*-//' | sed 's/\.mp3$//' | tr '_' ' ')"
    outpath="$dir/$(printf '%02d' "$n") - $artist - $title.mp3"
    url="https://archive.org/download/$item/$(enc "$remote")"
    fetch "$url" "$outpath" "track $n ($artist - $title)"
  done
done

# ---------------------------------------------------------- the CC album
dir="$MEDIA_ROOT/music/$SAX_ALBUM"
head2 "$SAX_ALBUM"
fetch_cover "$SAX_ITEM" "$dir"
for spec in "${SAX_TRACKS[@]}"; do
  remote="${spec%%|*}"; dest="${spec#*|}"
  url="https://archive.org/download/$SAX_ITEM/$(enc "$remote")"
  fetch "$url" "$dir/$dest.mp3" "$dest"
done

printf '\n'
ok "music add complete"
du -sh "$MEDIA_ROOT/music" | awk '{printf "  music dir now %s\n", $1}'

head2 "Asking Jellyfin to pick them up"
bash "$ROOT/scripts/11-demo-library.sh" --scan || true

printf '\n'
say "Music browser: http://annualday.local:8096  ->  Music"
say "Anyone on the network can play these - no account needed."