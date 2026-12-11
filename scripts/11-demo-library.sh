#!/usr/bin/env bash
# ==============================================================================
#  11-demo-library.sh - fill the media libraries with playable demo content
#
#  WHY THIS EXISTS
#  --------------
#  A media server with one clip in it does not demonstrate anything. Visitors
#  tap "Films", see a single row, and conclude the thing is broken. The grid,
#  the row of "Recommended", the search box and the resume row only look real
#  when there is enough in them.
#
#  WHAT IT MAKES - AND WHAT IT DELIBERATELY DOES NOT
#  -------------------------------------------------
#  This script GENERATES placeholder media with ffmpeg. It does not download,
#  copy or include anyone's copyrighted films. Shipping real commercial movies
#  on this box would be the same infringement that apps like MovieBox already
#  commit, and it is not something to build into a showcase. What it makes
#  instead is genuinely playable video of the right shape: real H.264 in an MP4
#  container, real AAC audio, real 1280x720, real durations between 20 and 75
#  seconds - so Jellyfin, the transcode path, the Range requests, the seek bar
#  and the resume banner are all genuinely exercised by the demo.
#
#  The clips are labelled as samples in their titles. Anyone who asks "is this
#  a real film?" gets the honest answer, and the operator can drop real files in
#  instead - see --howto at the bottom.
#
#  MODES
#  -----
#    (default)   generate anything missing, then ask Jellyfin to rescan
#    --check     report what is present, generate nothing
#    --scan      only trigger a Jellyfin library rescan
#    --clean     delete everything this script generated (real files untouched)
#    --howto     print how to add your own media
#
#  Idempotent: a clip that already exists is left alone, so re-running after a
#  reboot or before an exhibition costs nothing and never re-encodes.
# ==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/config/project.env"

MEDIA_ROOT="${MEDIA_ROOT:-$ROOT/media}"
FONT="/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
MARKER=".demo-library"      # records which files we generated, for --clean

say()  { printf '   %s\n' "$*"; }
ok()   { printf '  \033[32m[ok]\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }
head2(){ printf '\n== %s\n' "$*"; }

# ------------------------------------------------------------------------------
# !! DO NOT START A FILENAME WITH "Sample" - AND THAT IS NOT A STYLE RULE !!
# ------------------------------------------------------------------------------
# Jellyfin has an "extras" classifier. A video file whose name BEGINS with a
# keyword from its extras list is not treated as a film at all - it is treated
# as a bonus file belonging to some film, and if there is no film to attach it
# to, Jellyfin throws it away. No error, no warning, no log line. The file sits
# on disk, plays perfectly with ffprobe, and simply never appears.
#
# Measured on this box, one scan, four files with byte-identical content:
#     Sample Probe One (2026).mp4      -> DROPPED, never enters the library
#     Trailer Probe Two (2026).mp4     -> indexed as a movie
#     Featurette Probe Three (2026).mp4-> indexed as a movie
#     ZWample Reel Probe (2026).mp4    -> indexed as a movie
#
# "Sample" is the word that bites. This script originally named every clip
# "Demo Reel NN" and every photo "Sample NN.png", and eight of nine films and
# all six photos vanished from the library with no explanation anywhere. If you
# rename anything here, do not start a filename with Sample.
# ------------------------------------------------------------------------------
# The catalogue.
#
# Format:  <relative path>|<seconds>|<ffmpeg source>|<extra source args>
#
# Sources are deliberately cheap to encode: this box has no fan, and an
# encode that pins all four cores for minutes is exactly how you cook it. The
# mandelbrot/cellauto sources are avoided for that reason.
# ------------------------------------------------------------------------------
FILMS=(
  "films/Demo Reel 01 - Sunrise Gradient (2026).mp4|45|gradients|size=1280x720:speed=0.02"
  "films/Demo Reel 02 - Colour Bars (2026).mp4|30|smptebars|size=1280x720"
  "films/Demo Reel 03 - Motion Test (2026).mp4|35|testsrc2|size=1280x720:rate=25"
  "films/Demo Reel 04 - Deep Blue (2025).mp4|40|gradients|size=1280x720:speed=0.015"
  "films/Demo Reel 05 - SMPTE Grid (2025).mp4|25|smptebars|size=1280x720"
  "films/Demo Reel 06 - Rainbow Bars (2024).mp4|50|testsrc2|size=1280x720:rate=25"
  "films/Demo Reel 07 - Sunset Gradient (2024).mp4|38|gradients|size=1280x720:speed=0.03"
  "films/Demo Reel 08 - Countdown (2023).mp4|55|testsrc2|size=1280x720:rate=25"
  # A plain-named showreel so the grid has one item without a "Reel" label, to
  # show the player running at length. It was originally created by hand and so
  # was invisible to `--clean`; it is in the list now so a fresh build
  # recreates it and --clean removes it like everything else.
  "films/DEMO-Showreel-720p.mp4|30|testsrc2|size=1280x720:rate=25"
)

SERIES=(
  "series/Annual Day Diaries/Season 01/Annual Day Diaries - S01E01 - Arrival.mp4|22|testsrc2|size=1280x720:rate=25"
  "series/Annual Day Diaries/Season 01/Annual Day Diaries - S01E02 - The Tour.mp4|24|gradients|size=1280x720:speed=0.03"
  "series/Annual Day Diaries/Season 01/Annual Day Diaries - S01E03 - Cloud Setup.mp4|26|smptebars|size=1280x720"
  "series/Annual Day Diaries/Season 01/Annual Day Diaries - S01E04 - Uptime.mp4|21|testsrc2|size=1280x720:rate=25"
)

# Audio-only placeholders so the Music library is not an empty folder either.
TRACKS=(
  "music/Chill Loop.mp3|30"
  "music/Evening Piano.mp3|34"
  "music/Kitchen Radio.mp3|28"
)

# Records are split with IFS read, not with ${var%%|*} chains: a 4-field
# record cannot be split that way, and the failure is silent - ffmpeg simply
# receives the wrong arguments and complains about a filter description.
# ------------------------------------------------------------------------------
# make_clip <output path> <seconds> <source> <source args> <label>
# ------------------------------------------------------------------------------
make_clip() {
  local out="$1" secs="$2" src="$3" sargs="$4" label="$5"
  local tmp="${out}.part.mp4"

  # -c:v libx264 / veryfast keeps the CPU spike short and the files small.
  # -g 48 gives a keyframe every 2s so seeking in the demo feels instant.
  # The sine tone gives every clip a real audio track, so the player's volume
  # control and the audio-track picker have something to act on.
  ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "${src}=${sargs}:duration=${secs}" \
    -f lavfi -i "sine=frequency=320:duration=${secs}:sample_rate=48000" \
    -filter_complex "[0:v]drawtext=fontfile=${FONT}:text='${label}':fontcolor=white@0.85:fontsize=42:x=(w-text_w)/2:y=(h-text_h)/2:box=1:boxcolor=black@0.45:boxborderw=18[v]" \
    -map "[v]" -map 1:a \
    -c:v libx264 -preset veryfast -crf 30 -pix_fmt yuv420p \
    -profile:v baseline -level 3.1 -g 48 -sc_threshold 0 \
    -c:a aac -b:a 96k -ac 2 \
    -t "$secs" -movflags +faststart \
    "$tmp" </dev/null

  mv -f "$tmp" "$out"
}

make_track() {
  local out="$1" secs="$2"
  local tmp="${out}.part.mp3"
  ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "sine=frequency=220:duration=${secs}:sample_rate=44100" \
    -af "volume=0.25" -c:a libmp3lame -b:a 96k -t "$secs" \
    "$tmp" </dev/null
  mv -f "$tmp" "$out"
}

make_photo() {
  local out="$1" label="$2"
  local tmp="${out}.part.png"
  ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "gradients=size=1280x960:speed=0.02:duration=1" \
    -frames:v 1 \
    -vf "drawtext=fontfile=${FONT}:text='${label}':fontcolor=white@0.9:fontsize=44:x=(w-text_w)/2:y=(h-text_h)/2:box=1:boxcolor=black@0.4:boxborderw=16" \
    "$tmp" </dev/null
  mv -f "$tmp" "$out"
}

# ------------------------------------------------------------------------------
# Nextcloud photo upload (WebDAV)
# ------------------------------------------------------------------------------
# Why these photos go to Nextcloud and not Jellyfin: see the long note in
# scripts/10-jellyfin-setup.sh. Short version - this Jellyfin build refuses to
# index still images, so a photo library there is a permanently empty shelf.
# Nextcloud is the cloud half of this box and its Photos app is exactly the
# right home for them.
#
# The upload has to go through WebDAV (or the web UI). You cannot copy files
# straight into /srv/annualday/nextcloud/data/<user>/files and run occ
# files:scan, because server-side encryption is enabled: Nextcloud expects
# encrypted blobs on disk, and a plain PNG dropped there is treated as a
# corrupt file. WebDAV is the supported path and it encrypts on the way in.
nc_upload() {
  local user="$1" pass="$2" localdir="$3" remote="$4"
  local host='annualday.local'      # a trusted domain; the Host header must match
  local base="http://127.0.0.1:${NEXTCLOUD_PORT:-8080}/remote.php/dav/files/$user"
  local auth=(-u "$user:$pass")
  local created=0 uploaded=0

  # MKCOL creates the collection. 201 = created, 405 = already exists; both fine.
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -X MKCOL --max-time 20 \
            -H "Host: $host" "${auth[@]}" "$base/$remote/")"
  [[ "$code" == "201" || "$code" == "405" ]] && created=1

  local f
  for f in "$localdir"/*.png; do
    [[ -e "$f" ]] || continue
    # The URL must be percent-encoded. These files are "Demo Photo NN.png" and
    # a raw space makes curl refuse the URL outright ("bad/illegal format"),
    # which surfaces as HTTP 000 and looks like a server problem.
    local encname
    encname="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))' \
                 "$(basename "$f")" 2>/dev/null)"
    [[ -n "$encname" ]] || encname="$(basename "$f")"
    code="$(curl -s -o /dev/null -w '%{http_code}' -T "$f" --max-time 60 \
              -H "Host: $host" "${auth[@]}" "$base/$remote/$encname")"
    [[ "$code" == "201" || "$code" == "204" ]] && uploaded=$((uploaded+1))
  done
  printf '%s %s' "$created" "$uploaded"
}

# ------------------------------------------------------------------------------
# Jellyfin rescan
# ------------------------------------------------------------------------------
jf_token() {
  local pw user
  user="$(grep -m1 '^NEXTCLOUD_ADMIN_USER=' "$ROOT/config/secrets.env" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
  pw="$(grep -m1 '^JELLYFIN_ADMIN_PASSWORD=' "$ROOT/config/secrets.env" 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
  [[ -n "$user" && -n "$pw" ]] || return 1
  local base='MediaBrowser Client="AnnualDayLib", Device="Pi", DeviceId="annualday-library", Version="1.0"'
  local tok
  tok="$(curl -s --max-time 20 -X POST \
      -H "Authorization: $base" -H 'Content-Type: application/json' \
      -d "{\"Username\":\"$user\",\"Pw\":\"$pw\"}" \
      http://127.0.0.1:8096/Users/AuthenticateByName \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("AccessToken",""))' 2>/dev/null || true)"
  [[ -n "$tok" ]] || return 1
  printf '%s, Token="%s"' "$base" "$tok"
}

trigger_scan() {
  local auth
  auth="$(jf_token)" || { warn "could not authenticate to Jellyfin; run --scan later"; return 1; }

  # POST /Library/Refresh is the ONLY working way to ask for a rescan.
  #
  # These do not exist in Jellyfin 12 and all return 404:
  #   POST /Library/VirtualFolders/{id}/Refresh
  #   POST /Library/VirtualFolders/{name}/Paths
  #   POST /Library/MediaPaths
  # The "id" route was the obvious choice and it fails silently - the script
  # reported "asked Jellyfin to refresh 4 libraries" while nothing was scanned
  # at all. Verify any Jellyfin route before trusting it in an automation
  # script: check the returned status code, not just that curl did not error.
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST --max-time 30 \
            -H "Authorization: $auth" \
            'http://127.0.0.1:8096/Library/Refresh')"
  if [[ "$code" == "204" || "$code" == "200" ]]; then
    ok "library rescan requested (HTTP $code)"
  else
    warn "rescan request returned HTTP $code - Jellyfin may not have scanned"
  fi
  say "items appear in the UI within about a minute; no restart needed"
}

record() { printf '%s\n' "$1" >> "$MEDIA_ROOT/$MARKER"; }

# ------------------------------------------------------------------------------
mode="build"
case "${1:-}" in
  --check) mode="check" ;;
  --scan)  mode="scan"  ;;
  --clean) mode="clean" ;;
  --howto) mode="howto" ;;
  "")      mode="build" ;;
  *) die "unknown option: $1 (try --howto)" ;;
esac

command -v ffmpeg >/dev/null || die "ffmpeg not installed on the host"

if [[ "$mode" == "howto" ]]; then
  cat <<'EOF'
  Adding your own media
  ---------------------
  Films, series and music go in the media folders and Jellyfin finds them by
  itself. Photos do NOT go here - this Jellyfin build will not index still
  images, so upload those through the Nextcloud web UI instead (that is what
  the cloud half of this box is for).

    films/    -> Jellyfin Films library    .mp4 .mkv .avi .mov .m4v
    series/   -> Jellyfin Series library   <Show>/Season 01/<Show> - S01E01 - Title.ext
    music/    -> Jellyfin Music library    .mp3 .flac .m4a .ogg
    photos/   -> NOT a Jellyfin library    source material for the Nextcloud upload

  Then either wait about a minute, or force a Jellyfin rescan immediately:

    sudo bash scripts/11-demo-library.sh --scan

  Naming matters. Jellyfin takes the title from the filename, so
  "Some Film (2021).mp4" shows up as "Some Film" dated 2021, and anything with
  no brackets just shows the whole filename including .mp4.

  Keep the year in brackets and the grid looks right:

    films/Big Buck Bunny (2008).mp4
    series/Annual Day Diaries/Season 02/Annual Day Diaries - S02E01 - Name.mp4

  DO NOT start a filename with the word "Sample". Jellyfin reads that as an
  "extra" (a bonus clip belonging to some film) and silences it - the file
  stays on disk and never appears in any library. See the note at the top of
  this script. This exact trap cost real time here: every demo clip was named
  "Sample Reel NN" and eight films and all the photos vanished with no error.

  This box has no fan. Copying a large 4K film in will heat the CPU, and
  transcoding it on demand will too. 720p H.264 plays smoothly; check the
  temperature with `vcgencmd measure_temp` if a visitor complains of stutter.
EOF
  exit 0
fi

head2 "Media root: $MEDIA_ROOT"

if [[ "$mode" == "clean" ]]; then
  if [[ -f "$MEDIA_ROOT/$MARKER" ]]; then
    n=0
    while IFS= read -r rel; do
      [[ -n "$rel" ]] || continue
      rm -fv "$MEDIA_ROOT/$rel" >/dev/null && n=$((n+1))
    done < "$MEDIA_ROOT/$MARKER"
    rm -f "$MEDIA_ROOT/$MARKER"
    ok "removed $n generated file(s); anything you added yourself is untouched"
  else
    say "nothing recorded as generated, so nothing removed"
  fi
  exit 0
fi

made=0; skipped=0
count_total() { printf '%s\n' "$@" | grep -c . ; }

if [[ "$mode" == "check" ]]; then
  head2 "Films"
  for spec in "${FILMS[@]}"; do
    rel="${spec%%|*}"; out="$MEDIA_ROOT/$rel"
    if [[ -s "$out" ]]; then printf '   %-62s %s\n' "$(basename "$rel")" "$(du -h "$out" | cut -f1)"; ((++skipped))
    else printf '   %-62s MISSING\n' "$(basename "$rel")"; fi
  done
  head2 "Series"
  for spec in "${SERIES[@]}"; do
    rel="${spec%%|*}"; out="$MEDIA_ROOT/$rel"
    if [[ -s "$out" ]]; then printf '   %-62s %s\n' "$(basename "$rel")" "$(du -h "$out" | cut -f1)"; ((++skipped))
    else printf '   %-62s MISSING\n' "$(basename "$rel")"; fi
  done
  head2 "Music"
  for spec in "${TRACKS[@]}"; do
    rel="${spec%%|*}"; out="$MEDIA_ROOT/$rel"
    if [[ -s "$out" ]]; then printf '   %-62s %s\n' "$(basename "$rel")" "$(du -h "$out" | cut -f1)"; ((++skipped))
    else printf '   %-62s MISSING\n' "$(basename "$rel")"; fi
  done
  head2 "Photos (source for the Nextcloud upload - NOT a Jellyfin library)"
  for n in 01 02 03 04 05 06; do
    rel="photos/Demo Photo ${n}.png"; out="$MEDIA_ROOT/$rel"
    if [[ -s "$out" ]]; then printf '   %-62s %s\n' "$(basename "$rel")" "$(du -h "$out" | cut -f1)"; ((++skipped))
    else printf '   %-62s MISSING\n' "$(basename "$rel")"; fi
  done
  printf '\n  %d present\n' "$skipped"
  exit 0
fi

[[ -f "$FONT" ]] || warn "font $FONT not found; clips will have no title text"

mkdir -p "$MEDIA_ROOT"/{films,series,music,photos}
: > "$MEDIA_ROOT/$MARKER"

head2 "Films"
for spec in "${FILMS[@]}"; do
  IFS='|' read -r rel secs src sargs <<< "$spec"
  out="$MEDIA_ROOT/$rel"
  label="$(basename "$rel" .mp4)"
  if [[ -s "$out" ]]; then say "skip  $(basename "$rel") (already there)"; ((++skipped)); continue; fi
  printf '  gen   %-58s' "$(basename "$rel")"
  make_clip "$out" "$secs" "$src" "$sargs" "$label"
  record "$rel"; ((++made)); printf ' %s\n' "$(du -h "$out" | cut -f1)"
done

head2 "Series"
for spec in "${SERIES[@]}"; do
  IFS='|' read -r rel secs src sargs <<< "$spec"
  out="$MEDIA_ROOT/$rel"
  label="$(basename "$rel" .mp4)"
  if [[ -s "$out" ]]; then say "skip  $(basename "$rel") (already there)"; ((++skipped)); continue; fi
  mkdir -p "$(dirname "$out")"
  printf '  gen   %-58s' "$(basename "$rel")"
  make_clip "$out" "$secs" "$src" "$sargs" "$label"
  record "$rel"; ((++made)); printf ' %s\n' "$(du -h "$out" | cut -f1)"
done

head2 "Music"
for spec in "${TRACKS[@]}"; do
  IFS='|' read -r rel secs <<< "$spec"
  out="$MEDIA_ROOT/$rel"
  if [[ -s "$out" ]]; then say "skip  $(basename "$rel") (already there)"; ((++skipped)); continue; fi
  printf '  gen   %-58s' "$(basename "$rel")"
  make_track "$out" "$secs"
  record "$rel"; ((++made)); printf ' %s\n' "$(du -h "$out" | cut -f1)"
done

head2 "Photos"
for n in 01 02 03 04 05 06; do
  rel="photos/Demo Photo ${n}.png"
  out="$MEDIA_ROOT/$rel"
  if [[ -s "$out" ]]; then say "skip  $(basename "$rel") (already there)"; ((++skipped)); continue; fi
  printf '  gen   %-58s' "$(basename "$rel")"
  make_photo "$out" "Demo Photo ${n}"
  record "$rel"; ((++made)); printf ' %s\n' "$(du -h "$out" | cut -f1)"
done

# Rebuild the marker from every managed file that EXISTS, not just the ones
# generated on this run. The build loop truncates the marker at the start and
# only appends files it actually creates, so on a re-run (where everything is
# "skip, already there") the marker ended up empty and --clean silently removed
# nothing. This rewrite makes --clean reliable on any run.
: > "$MEDIA_ROOT/$MARKER"
for spec in "${FILMS[@]}" "${SERIES[@]}" "${TRACKS[@]}"; do
  rel="${spec%%|*}"
  [[ -s "$MEDIA_ROOT/$rel" ]] && printf '%s\n' "$rel" >> "$MEDIA_ROOT/$MARKER"
done
for n in 01 02 03 04 05 06; do
  rel="photos/Demo Photo ${n}.png"
  [[ -s "$MEDIA_ROOT/$rel" ]] && printf '%s\n' "$rel" >> "$MEDIA_ROOT/$MARKER"
done

# There are no fixed Nextcloud accounts any more: each visitor creates their own
# on the portal. The photos therefore stay here as source material; upload them
# from a visitor account if the demo needs them (Nextcloud -> Photos -> Upload).
if [[ "$mode" == "build" ]]; then
  head2 "Photos"
  say "left in $MEDIA_ROOT/photos - upload from your own visitor account if needed"
  say "(Jellyfin deliberately does not index still images - see the note above)"
fi

printf '\n'
ok "generated $made file(s), skipped $skipped already present"
du -sh "$MEDIA_ROOT" | awk '{printf "  media root now %s\n", $1}'

if [[ "$mode" == "build" || "$mode" == "scan" ]]; then
  head2 "Asking Jellyfin to pick them up"
  trigger_scan || true
fi

printf '\n'
say "Films grid: http://annualday.local:8096  ->  Films"
say "Add your own media instead:  bash scripts/11-demo-library.sh --howto"
