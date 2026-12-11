#!/usr/bin/env bash
# ==============================================================================
#  13-add-free-films.sh  --  NexVault
#
#  Fills the Jellyfin library with films that are genuinely legal to download
#  and stream for free. Nothing here is "MovieBox-style" scraping of
#  copyrighted film & TV: every title below is either
#
#    * US public domain (pre-1928 releases, or later titles whose copyright was
#      not renewed / lapsed - e.g. Night of the Living Dead, Plan 9), or
#    * Creative Commons licensed open movies (Blender Foundation), or
#    * a public-domain TV series (The Adventures of Sherlock Holmes, 1954).
#
#  Sources are Internet Archive items. Each identifier, remote file name and
#  size below was hand-verified against archive.org's metadata API. The files
#  play straight from this Pi - no internet needed at the venue.
#
#  Modes
#  -----
#    (default)    download the curated film pack into $MEDIA_ROOT/films/
#    --series     ALSO add the public-domain TV series (a full 39-episode season)
#    --list       print the manifest + total size, download nothing
#    --scan       trigger a Jellyfin library rescan (no download)
#    -h | --help  this message
#
#  Idempotent + resumable: existing files are skipped, partial downloads are
#  resumed with curl -C -. Re-run any time to top up or repair.
#
#  These files are NOT recorded in .demo-library, so
#  `scripts/11-demo-library.sh --clean` leaves them alone (that clean is for
#  the generated placeholder reels). Remove real films with `rm` if ever needed.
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
# The curated film pack.
# Format:  identifier|remote file on archive.org|local file under films/|approx MB
# ------------------------------------------------------------------------------
# Creative Commons open movies (Blender Foundation)
FILMS=(
  "BigBuckBunny_124|Content/big_buck_bunny_720p_surround.mp4|Big Buck Bunny (2008).mp4|62"
  "Sintel|sintel-2048-surround.mp4|Sintel (2010).mp4|311"
  "Tears-of-Steel|tears_of_steel_720p.mp4|Tears of Steel (2012).mp4|76"
  "CosmosLaundromatFirstCycle|Cosmos Laundromat - First Cycle (1080p).mp4|Cosmos Laundromat (2015).mp4|220"
)
# US public-domain classics
FILMS+=(
  "TheGeneral_201312|The-General-v2.mp4|The General (1926).mp4|709"
  "Nosferatu1922|Nosferatu.mp4|Nosferatu (1922).mp4|574"
  "Metropolis1927EnglishVersion|Metropolis_1927_English_Version.mp4|Metropolis (1927).mp4|737"
  "ATripToTheMoon1902|A Trip to the Moon (1902).mp4|A Trip to the Moon (1902).mp4|241"
  "Night.Of.The.Living.Dead_1080p|NightOfTheLivingDead_1080p.mp4|Night of the Living Dead (1968).mp4|598"
  "plan-9-from-outer-space_202009|Plan 9 from Outer Space.mp4|Plan 9 from Outer Space (1959).mp4|773"
  "HisGirlFriday-1940|CaryGrant-1940-HisGirlFriday.mp4|His Girl Friday (1940).mp4|531"
)

# Public-domain TV series (the popular answer to "and series?"). The item holds
# 39 episodes named "Sherlock Holmes NN <Title>.mp4"; this script renames them
# into the Jellyfin-expected <Show> - S01ENN - <Title>.mp4 layout.
SERIES_ID="SherlockHolmes1954"
SERIES_NAME="The Adventures of Sherlock Holmes"
SERIES_YEAR="1954"

mode="films"
case "${1:-}" in
  --series) mode="series" ;;
  --list)   mode="list"   ;;
  --scan)   mode="scan"   ;;
  -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
  "")       mode="films"  ;;
  *) die "unknown option: $1" ;;
esac

command -v curl    >/dev/null || die "curl missing"
command -v python3 >/dev/null || die "python3 missing"

total_mb() {
  local mb=0 f
  for f in "${FILMS[@]}"; do mb=$(( mb + ${f##*|} )); done
  echo "$mb"
}

list_manifest() {
  head2 "Film pack (archive.org, public-domain + Creative Commons)"
  local min=0
  for f in "${FILMS[@]}"; do
    IFS='|' read -r id remote local mb <<< "$f"
    min=$((min + mb))
    printf '   %6s MB  %-60s  %s\n' "$mb" "$local" "$([ -s "$MEDIA_ROOT/films/$local" ] && echo "[downloaded]" || echo "--")"
  done
  printf '\n   %6d MB total (%d titles)\n' "$min" "${#FILMS[@]}"
  say "series flag:    bash scripts/13-add-free-films.sh --series   (+~3500 MB, 39 episodes)"
  say "download now:   bash scripts/13-add-free-films.sh"
}

# disk guard: needs <total MB> + margin, fails fast instead of mid-barrel
disk_guard() {
  local need_kb need=$1 avail
  need_kb=$(( (need + 512) * 1024 ))          # 512 MB breathing room
  avail="$(df -Pk "$MEDIA_ROOT" 2>/dev/null | tail -1 | awk '{print $4}')"
  [[ -n "$avail" ]] || die "cannot read free space on $MEDIA_ROOT"
  if (( avail < need_kb )); then
    die "only $((avail/1024)) MB free on $MEDIA_ROOT, need ~$((need_kb/1024)) MB - run --list to see the pack"
  fi
  say "disk OK: $((avail/1024)) MB free, need ~$((need+512)) MB"
}

# fetch <identifier> <remote> <local> <label> ; resumable, atomic on success
fetch() {
  local id="$1" remote="$2" local="$3" label="$4"
  local enc url part ps cl
  [[ -s "$local" ]] && { say "skip  $label (already downloaded)"; return 0; }
  enc="$(python3 - "$remote" <<'PY'
import sys
from urllib.parse import quote
print(quote(sys.argv[1]))
PY
)"
  url="https://archive.org/download/$id/$enc"
  part="$local.part"
  printf '  get   %-58s' "$label"
  if curl -fsSL --retry 4 --retry-delay 3 -C - -o "$part" "$url" 2>/dev/null; then
    mv -f "$part" "$local"
    say "done  $(du -h "$local" | cut -f1)"
    return 0
  fi
  # Either genuinely failed, or resume hit a 416 (part already complete): the
  # archive server supports ranges, so check content-length vs part size.
  cl="$(curl -sIL --max-time 20 "$url" 2>/dev/null | grep -i '^content-length:' | tail -1 | tr -d '\r' | awk '{print $2}')"
  ps="$(stat -c %s "$part" 2>/dev/null || echo 0)"
  if [[ -n "$cl" && "$ps" -ge $(( cl - 1024 )) ]]; then
    mv -f "$part" "$local"
    say "done  (part was complete) $(du -h "$local" | cut -f1)"
    return 0
  fi
  say "FAILED - re-run to resume from $(du -h "$part" 2>/dev/null | cut -f1 || echo 0)"
  return 1
}

# ---------------------------------------------------------------------- modes
if [[ "$mode" == "list" ]]; then list_manifest; exit 0; fi

if [[ "$mode" == "scan" ]]; then
  bash "$ROOT/scripts/11-demo-library.sh" --scan
  exit 0
fi

mkdir -p "$MEDIA_ROOT/films"
disk_guard "$(total_mb)"

head2 "Films -> $MEDIA_ROOT/films"
made=0
for f in "${FILMS[@]}"; do
  IFS='|' read -r id remote local mb <<< "$f"
  if fetch "$id" "$remote" "$MEDIA_ROOT/films/$local" "${local%.mp4}"; then
    made=$((made+1))
  fi
done

# ---------------------------------------------------------------------- series
if [[ "$mode" == "series" ]]; then
  dir="$MEDIA_ROOT/series/$SERIES_NAME ($SERIES_YEAR)/Season 01"
  mkdir -p "$dir"
  head2 "Series -> $dir (39 episodes)"
  eps=()
  mapfile -t eps < <(python3 - "$SERIES_ID" <<'PY'
import json, subprocess, sys, re
id = sys.argv[1]
raw = subprocess.check_output(["curl","-s","--max-time","30",f"https://archive.org/metadata/{id}"])
d = json.loads(raw)
pat = re.compile(r"^Sherlock Holmes (\d+)\s+(.+)\.mp4$")
matches = [pat.match(f.get("name","")) for f in d.get("files", [])]
matches = [m for m in matches if m]
matches.sort(key=lambda m: int(m.group(1)))
for m in matches:
    print(f"{int(m.group(1)):02d}|{m.group(2)}")
PY
)
  n=0
  for ep in "${eps[@]}"; do
    [[ -n "$ep" ]] || continue
    nn="${ep%%|*}"; rest="${ep#*|}"
    remote="Sherlock Holmes ${nn#0} $rest.mp4"
    local="$dir/$SERIES_NAME ($SERIES_YEAR) - S01E$nn - $rest.mp4"
    if fetch "$SERIES_ID" "$remote" "$local" "S01E$nn $rest"; then
      n=$((n+1))
    fi
  done
  say "$n episode(s) present"
fi

printf '\n'
ok "film pack done (${made}/${#FILMS[@]} titles present)"
du -sh "$MEDIA_ROOT" | awk '{printf "  media root now %s\n", $1}'

head2 "Asking Jellyfin to pick them up"
bash "$ROOT/scripts/11-demo-library.sh" --scan || true

printf '\n'
say "Films grid: http://annualday.local:8096  ->  Films"
say "These are real films; 'scripts/11-demo-library.sh --clean' will NOT remove them."