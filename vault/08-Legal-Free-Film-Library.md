---
title: Legal Free Film Library
tags: [annualday, jellyfin, films, legal, archiveorg]
date: 2026-10-12
status: active
---

# Legal Free Films &amp; Music (no, really — legal)

> [!info] The short version
> The Films grid on this box is filled by
> `bash scripts/13-add-free-films.sh` and the Music tab by
> `bash scripts/14-add-free-music.sh`. Everything they download is **public
> domain** or **Creative Commons** — genuinely free to copy and stream — from
> Internet Archive items whose identifiers and files were hand-verified
> against archive.org's metadata API. Files are stored on the Pi, so they
> play with **no internet** at the venue.

## Why this and not "MovieBox-style"

MovieBox / moviebox-tui are scrapers for pirated copies of films and series
that are *under copyright*. Wiring one into this showcase would be the illegal
part of this whole box, and it is deliberately not here. The closest legal
version of that request is the pack below: a real catalog, browsed on the phone
in Jellyfin, streamed free, offline. It is not "everything ever made" — nothing
legal is — but it is a lot, and it all just works.

## Usage

```bash
cd ~/annualday-cloud

bash scripts/13-add-free-films.sh            # download the film pack (11 titles, ~4.8 GB)
bash scripts/13-add-free-films.sh --series   # also add the 39-episode PD series (~3.4 GB)
bash scripts/13-add-free-films.sh --list     # manifest + sizes, touch nothing
bash scripts/13-add-free-films.sh --scan     # only trigger a Jellyfin rescan
```

- **Idempotent & resumable** — re-running skips what exists and resumes
  half-downloaded files (`curl -C -`), so it doubles as a repair tool.
- **Disk-guarded** — it refuses to start if the box lacks room for the pack
  plus 512 MB of headroom.
- On success it calls `scripts/11-demo-library.sh --scan`, so new films appear
  in the Jellyfin grid within about a minute, no restart.

## The pack

| Title (year) | Status | From |
|---|---|---|
| Big Buck Bunny (2008) | Creative Commons BY 3.0 | Blender Foundation |
| Sintel (2010) | Creative Commons BY 3.0 | Blender Foundation |
| Tears of Steel (2012) | Creative Commons BY 3.0 | Blender Foundation |
| Cosmos Laundromat (2015) | Creative Commons BY 4.0 | Blender Foundation |
| A Trip to the Moon (1902) | Public domain | Internet Archive |
| The General (1926) | Public domain | Internet Archive |
| Metropolis (1927) | Public domain (this cut) | Internet Archive |
| Nosferatu (1922) | Public domain | Internet Archive |
| Night of the Living Dead (1968) | Public domain (no copyright notice) | Internet Archive |
| Plan 9 from Outer Space (1959) | Public domain (no copyright notice) | Internet Archive |
| His Girl Friday (1940) | Public domain (US copyright not renewed) | Internet Archive |
| The Adventures of Sherlock Holmes (1954) | Public domain TV series, 39 episodes | Internet Archive |

All are H.264 + AAC in an MP4 container, so phones **direct-play** them —
Jellyfin metrics on this box show zero transcoding for the pack.

## On disk

- Films: `films/<Title> (<Year>).mp4` — the same flat-file convention as the
  demo reels, matching what the Jellyfin Films library (`/media/films`) already
  scans.
- Series: `series/The Adventures of Sherlock Holmes (1954)/Season 01/
  The Adventures of Sherlock Holmes (1954) - S01E<NN> - <Episode>.mp4`, the same
  layout as `Annual Day Diaries`.
- The film pack totals ~4.8 GB; the series adds ~3.4 GB. On this box's 29 GB
  root that leaves ~5-9 GB free for Nextcloud uploads and backups. Re-run
  `--list` for the exact current numbers.

## Housekeeping

- `scripts/11-demo-library.sh --clean` **will not remove these** — that clean
  only deletes the generated placeholder reels listed in `.demo-library`. Real
  films are removed manually:
  ```bash
  rm -i /srv/annualday/media/films/*.mp4      # see --list for the film names
  ```
- Backups (`backup.sh`) deliberately do **not** include `/srv/annualday/media`,
  so the films do not bloat the nightly snapshot (config/data only).

## Legal music, too (`scripts/14-add-free-music.sh`)

The Music tab (Jellyfin Music library → `/media/music`) is filled the same legal
way, but small on purpose:

```bash
bash scripts/14-add-free-music.sh            # 30 songs, ~250 MB total
bash scripts/14-add-free-music.sh --retag    # regroup as albums (see below)
bash scripts/14-add-free-music.sh --list     # manifest, touch nothing
bash scripts/14-add-free-music.sh --scan     # only trigger a Jellyfin rescan
```

- **Sources**: Free Music Archive "top 40" charts for **2011 / 2010 / 2008**
  (item `freemusiccharts.songs20NN`) — CC-licensed songs by real artists,
  8 hand-picked tracks per year — plus **The Atypical Quartet – Welcome To
  Saxophone City** (`WelcomeToSaxophoneCity`), a CC album of 6 tracks.
- Each track keeps its **own artist and title** tags from the artists who made
  it. `--retag` only sets the *album* grouping ("Free Music Charts YYYY",
  "Welcome To Saxophone City") and a track number, then force-refreshes
  Jellyfin — a plain rescan is not enough, because Jellyfin caches the tags it
  read at first import and will show "one song per album" otherwise.
- Album art comes from the item thumbs as `folder.jpg` in each album folder.
- Housekeeping is identical to the films: not recorded in `.demo-library`, so
  `scripts/11-demo-library.sh --clean` never touches the songs, and backups
  exclude `/media`.

- Related: [[07-Visitor-Portal-and-Name]], [[06-Runbook-Troubleshooting]],
  and `scripts/11-demo-library.sh --howto` for the naming rules (never start a
  filename with the word *Sample*).