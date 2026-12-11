---
title: Runbook and Troubleshooting
tags: [runbook, troubleshooting, operations]
date: 2026-10-01
---

# Runbook & Troubleshooting

Ordered by how likely each problem is to happen during an actual exhibition.

## The 30-second triage

```bash
bash ~/annualday-cloud/scripts/05-healthcheck.sh
```

`READY FOR DEMO` → nothing to do. `NOT READY` → look for the `[FAIL]` lines.
That script covers 90% of what can go wrong.

## Reboot to cloud in under two minutes

Everything has `restart: unless-stopped`, plus systemd ordering, so a plain
reboot comes back on its own.

```bash
sudo reboot
# from cold power to working cloud:
docker ps                                   # all containers running
curl -s localhost:8080/status.php            # {"installed":true,...}
sudo bash scripts/03-wifi-hotspot.sh --status   # AP still there
```

| Component | Startup time | Why |
|---|---|---|
| Postgres | ~5 s | Small DB, no tuning needed |
| Redis | ~1 s | Append-only, tiny |
| Nextcloud | ~30–60 s | Apache + PHP + migrations on first boot |
| Jellyfin | ~20–40 s | Database and library metadata |
| Hotspot | ~5 s | NetworkManager profile autoconnects |

Do a real timed reboot test **before** the exhibition. It is the single most
useful five minutes of preparation.

## Symptom table

| Symptom | Likely cause | Fix |
|---|---|---|
| `docker: command not found` | Bootstrap never ran | `sudo bash scripts/00-bootstrap-root.sh` |
| `permission denied` on `/var/run/docker.sock` | Not in `docker` group yet | `newgrp docker`, or re-login |
| CasaOS install failed on trixie | Unsupported OS | Expected — use Portainer: `docker compose -f docker-compose.portainer.yml up -d` |
| Nextcloud shows the setup wizard | Wizard never completed | `docker exec -u www-data ad_nextcloud php occ maintenance:install --admin-user=... ` or open the wizard |
| `db` will not start, `pg_isready` fails | Data directory owned by the wrong uid, or `/srv` full | `docker logs ad_db \| tail -20`, then `df -h /srv/annualday` |
| Port already allocated | Something else took 8080/8096 | `ss -tlnp \| grep 8080`, stop it, or change `project.env` |
| Jellyfin restarts in a loop | `PUID`/`PGID` mismatch on `/config` | `sudo chown -R $(grep ^PUID config/secrets.env \| cut -d= -f2):… /srv/annualday/jellyfin/config` |
| Jellyfin plays nothing, spins | Media unreadable or cold SD read | `docker exec ad_jellyfin test -r /media && echo ok` |
| Jellyfin transcodes and stalls | 4 cores can't keep up at that resolution | Cap concurrent transcodes to 2; use 720p samples |
| "This account is temporarily locked" | Brute-force throttle hit | Wait it out. Never demo by guessing passwords |
| Visitor sees "No internet" | Expected — the AP is closed, no internet is shared | Join `AnnualDay-Cloud`, then use `annualday.local`; "no internet" is by design |
| Container healthy but page slow | Everything is on the SD card | Move `/srv/annualday` to the USB drive |
| Disk 100% full | Backups and images accumulated | `docker system prune -af --volumes` (loses nothing in `/srv`), `journalctl --vacuum-size=50M` |
| Pi rebooting itself | Under-voltage or overheating | `vcgencmd get_throttled`; use the 27 W PSU and a cooler |
| Pi sits at 84–85 °C but the stack is quiet | A GUI desktop session, not Docker | Compare `docker stats` (all ~0%) with `top` (terminal + `labwc`); close the GUI |
| OOM killed a container | 4 GB exhausted | `docker inspect --format '{{.State.OOMKilled}}' <c>`, raise the caps in `project.env` |
| App page loads but returns HTTP 400 through the gateway | A `location` block redefined one `proxy_set_header`, dropping `Host` | Re-state **all** `proxy_set_header` inside that `location` — see [[#The reverse-proxy gateway]] |
| "Go to portal" badge missing, but only for some browsers | Upstream sent gzipped HTML so `sub_filter` never saw it | `proxy_set_header Accept-Encoding ""` — see [[#The reverse-proxy gateway]] |
| Uploading a photo to Nextcloud returns 503 | Server-side encryption enabled with no module | `occ encryption:disable` — see [[#Nextcloud specific]] |
| Jellyfin library is empty though the files are there | Filenames starting with `Sample` are treated as extras and dropped | Rename — see [[#Jellyfin 12 API gotchas (learned the hard way)]] |
| Jellyfin restarts every few seconds with a migration error | Stale `migrations.xml` from Jellyfin 10.x | Delete it — see [[#Jellyfin 12 API gotchas (learned the hard way)]] |

## CPU temperature and throttling

```bash
vcgencmd measure_temp      # under 70 C is comfortable; 82+ is a problem
vcgencmd get_throttled     # 0x0 means healthy
```

Non-zero flags decode as:

| Value | Meaning | Action |
|---|---|---|
| `0x1` | Under-voltage | Replace the PSU. A phone charger will do this |
| `0x2` | ARM frequency capped | Check `cpufreq` governor |
| `0x4` | Currently throttled | Too hot — add airflow |
| `0x8` | Soft temperature limit | Same |
| `0x40000` | Reboot pending | A firmware/kernel update is waiting; reboot deliberately |

**`0xe0008` is what a long GUI session produces:** soft limit *now* (`0x8`) plus
freq-capped / throttled / soft-limit in the since-boot bits (`0xe0000`). It does
**not** mean the services are heavy. `docker stats` at that exact moment shows
every container near 0% — the load is `x-terminal-emulator` and the `labwc`
compositor drawing a desktop. Close the GUI session and the chip falls back to
~67 °C. The `thermal-guard` service caps the CPU at 2.0 GHz above 82 °C and
restores 2.4 GHz below 76 °C, so even a hot session slows down rather than
dying.

## Out of memory on a 4 GB box

```bash
docker stats --no-stream          # who is eating it
journalctl -k | grep -i 'killed process'
```

Typical resolutions, in order of effect:

1. Boot headless and free ~700 MB:
   ```bash
   sudo systemctl set-default multi-user.target
   ```
2. Lower the caps in `config/project.env`, then `bash scripts/04-deploy.sh --recreate`
3. Cap Jellyfin's transcode concurrency to 2 in the web UI
4. Turn off Uptime Kuma (the optional service) on the worst day
5. Add RAM — see [[01-Architecture-and-Hardware#Ram Upgrade Path]]

## Disk full

```bash
df -h / /srv/annualday
du -sh /srv/annualday/* | sort -h | tail
docker system df                                   # images, containers, volumes
journalctl --disk-usage
```

Reclaim, in this order:

```bash
docker image prune -af                  # old images - safe
docker container prune                 # stopped containers - safe
journalctl --vacuum-size=50M           # logs
sudo apt-get clean                     # apt cache
```

> [!danger] Never run this casually
> `docker system prune -af --volumes` deletes **named volumes**, which is where
> a Postgres database lives if you ever switch to volumes instead of bind
> mounts. This project uses bind mounts under `/srv/annualday`, so data
> survives — but verify with `docker inspect ad_db | grep Mounts` first.

## Network problems

```bash
ip -br addr                      # is wlan0 up with 192.168.42.1?
nmcli device status
sudo bash scripts/03-wifi-hotspot.sh --status
iw dev wlan0 info                # expect: type AP, ssid AnnualDay-Cloud
rfkill list                      # 'Hard blocked: yes' means the radio is off
sudo rfkill unblock wifi
dmesg | grep -i brcmf | tail     # Pi 5 Wi-Fi driver errors after suspend
```

### The visitor AP (`AnnualDay-Cloud`) is down

`wlan0` now hosts the visitor network, so if the AP is not visible **nobody**
can reach the showcase. Check the profile, the radio and the DHCP server:

```bash
nmcli -t -f DEVICE,STATE,CONNECTION device | grep wlan0
iw dev wlan0 info                        # type AP, ssid AnnualDay-Cloud
ip -4 addr show dev wlan0                # expect 192.168.42.1/24
systemctl status dnsmasq --no-pager      # DHCP for the AP subnet
```

Bring it back:

```bash
sudo nmcli con up annualday-ap           # autoconnect + priority 500
# wedged radio? cycle it - eth0 keeps the internet up, so this is safe:
sudo nmcli radio wifi off; sleep 6; sudo nmcli radio wifi on; sleep 12
sudo nmcli con up annualday-ap
```

If the `annualday-ap` profile is missing entirely, recreate it (it is closed:
manual IP, no NAT, no default route):

```bash
sudo bash scripts/03-wifi-hotspot.sh --ap
```

> [!warning] A radio cycle never touches `eth0`
> `eth0` (192.168.110.39) carries the internet and the admin session. Cycling
> `wlan0` does not disturb an established Ethernet link, so it is the safe
> recovery path.

### Phones connect to the AP but get no IP address

Symptoms: the phone lists `AnnualDay-Cloud` but never becomes usable, ending on
a `169.254.x` self-assigned address. The AP is fine; DHCP is not answering.

```bash
systemctl status dnsmasq --no-pager
ss -ulpn | grep ':67 '                 # expect a dnsmasq socket on port 67
sudo dnsmasq --test                    # config syntax
cat /etc/dnsmasq.d/annualday-ap.conf
sudo systemctl restart dnsmasq
```

The range is `192.168.42.10–120`, bound to `wlan0` only. A service drop-in orders
dnsmasq after `NetworkManager-wait-online`, so a `restart` is always safe:

```bash
ip -4 addr show dev wlan0              # 192.168.42.1/24
journalctl -u dnsmasq --no-pager -n 20
```

> [!note] "Connected, no internet" is the **expected** state
> dnsmasq hands out local-only DNS (every name answers `192.168.42.1`, no
> upstream) and a FORWARD rule rejects the `192.168.42.0/24` subnet, so phones
> reach the Pi and nothing else. That is the "no internet sharing" requirement,
> not a fault. The OS may still show its captive-portal sheet — that is our page.

### `wlan0` shows no address on the AP

If `ip -4 addr show dev wlan0` is empty even though `iw dev wlan0 info` says
`type AP`, the profile activated before its static address was applied:

```bash
sudo nmcli device reapply wlan0        # gentlest
# if still empty after ~10 s:
sudo nmcli --wait 60 con up annualday-ap
ip -4 addr show dev wlan0
avahi-resolve -4 -n annualday.local    # should answer 192.168.42.1
bash scripts/09-portal.sh --render     # refresh QR codes if the address changed
```

The showcase stays reachable meanwhile: `avahi` also advertises `eth0`, so
`annualday.local` falls back to `192.168.110.39` (wired) and the healthcheck
stays green — it accepts a live Wi-Fi *or* wired address.

### `annualday.local` does not resolve

```bash
systemctl status avahi-daemon
avahi-resolve -4 -n annualday.local
```

| Symptom | Cause | Fix |
|---|---|---|
| No response at all | Daemon stopped | `sudo systemctl restart avahi-daemon` |
| Resolves to `172.17.x` / `172.18.x` | Avahi advertising a Docker bridge | `sudo cp portal/avahi-daemon.conf /etc/avahi/ && sudo systemctl restart avahi-daemon` |
| Resolves to `127.0.0.1` | BOTH `wlan0` and `eth0` lack an IPv4 lease (no reachable network at all) | Fix whichever interface should carry visitors; see the sections above |
| Resolves on the Pi but not on a phone | iOS, or the phone is on a different network | Use the IP; see [[07-Visitor-Portal-and-Name]] |
| Did never resolve after a rename | Hostname changed, avahi not restarted | `sudo hostnamectl set-hostname annualday && sudo systemctl restart avahi-daemon` |

The bridge-address case is the nastiest, because the name appears to work and
then every page fails. `scripts/05-healthcheck.sh` warns about it explicitly.

### The portal page is missing or stale

```bash
docker ps --filter name=ad_portal          # is it running?
bash scripts/09-portal.sh --check          # health, index, QR, probe
docker logs ad_portal --tail 20
bash scripts/09-portal.sh                   # re-render and redeploy
```

The page is **generated**. Editing `portal/index.html` directly is pointless —
it gets overwritten. Edit `portal/index.html.in` and re-render.

## Nextcloud specific

```bash
occ status                                   # owncloudcore / maintenance / needsDbUpgrade
occ maintenance:mode --on|off                # stop visitors seeing the repair page
occ maintenance:repair
occ db:add-missing-indices
occ upgrade                                  # after a version bump
docker exec -u www-data ad_nextcloud php occ background:cron    # run a job now
```

**Stuck in maintenance mode** after a crash? Visitors see a scary repair page.
Clear it fast:

```bash
docker exec -u www-data ad_nextcloud php occ maintenance:mode --off
```

**Locked out of admin** because of the brute-force throttle:

```bash
docker exec -u www-data ad_nextcloud php occ user:resetpassword admin 'NewPassword1!'
```

### Uploads return HTTP 503 (`No default encryption module defined`)

The web UI loads fine, but *any* upload — WebDAV from a phone, or
`scripts/11-demo-library.sh` seeding the demo photos — comes back **503**. The
cause is server-side encryption being enabled while the image has no usable
encryption module. Confirm in three commands:

```bash
docker exec -u www-data ad_nextcloud php occ encryption:status        # enabled: true, defaultModule: <empty>
docker exec -u www-data ad_nextcloud php occ encryption:list-modules  # <empty>
docker exec -u www-data ad_nextcloud php occ encryption:disable
```

Then a `PUT` should return `201`. The fix is baked into
`scripts/06-security-hardening.sh`, which disables encryption on every run —
see [[03-Security-and-Encryption]] for why off is the right call here.

| Wrong WebDAV symptom | Actually means |
|---|---|
| `status=000`, `curl: (3) URL using bad/illegal format` | The filename has a space; percent-encode it |
| `status=503`, `<s:message>` mentions encryption | The missing-module problem above |
| `405 The resource you tried to create already exists` | Harmless — `MKCOL` on an existing folder |


## Jellyfin specific

```bash
docker logs ad_jellyfin --tail 40
docker exec ad_jellyfin test -r /media && echo "media readable"
```

- **No library items?** Library path must be `/media` *inside* the container,
  which is `${MEDIA_ROOT}` on the host. Adding `/srv/...` inside the container
  does not exist.
- **Nothing transcodes?** Check Jellyfin's Playback settings — if "Enable
  hardware acceleration" is ticked, the Pi 5 has no encoder and it will fail
  silently. Leave it off and transcode on CPU.
- **Direct play instead of transcoding** is the fix for smooth playback. Match
  the sample's codec to what phones decode natively (H.264 + AAC).

### Jellyfin 12 API gotchas (learned the hard way)

These cost real time to work out, so they are written down rather than
rediscovered.

```bash
bash scripts/10-jellyfin-setup.sh --check    # wizard state + demo logins
bash scripts/10-jellyfin-setup.sh            # idempotent full setup
```

**1. Authentication uses the `Authorization` header, not `X-Emby-Authorization`.**
Jellyfin 12 dropped the old header. With the wrong one, every call fails with a
misleading error rather than a 401:

```
System.ArgumentNullException: Value cannot be null. (Parameter 'request.App')
```

The working form is:

```
Authorization: MediaBrowser Client="...", Device="...", DeviceId="...", Version="..."
```

**2. The first-run wizard has a mandatory order:**

```
POST /Startup/Configuration   -> 204
POST /Startup/RemoteAccess   -> 204
POST /Startup/User            -> 204   creates the account
POST /Startup/Complete        -> 204   NOW it is closed
```

Calling `Complete` before `User` leaves the server reporting
`StartupWizardCompleted: true` with **zero users** — it looks configured, but
there is no way back in through the API. If that happens:

```bash
sudo sed -i 's|<IsStartupWizardCompleted>true</IsStartupWizardCompleted>|<IsStartupWizardCompleted>false</IsStartupWizardCompleted>|' \
  /srv/annualday/jellyfin/config/config/system.xml
docker restart ad_jellyfin
bash scripts/10-jellyfin-setup.sh
```

Note the path is `config/config/system.xml` inside the container — the nested
`config/` directory is not a typo.

**3. 10.10.7 could not complete the wizard at all** (`Sequence contains no
elements` from `/Startup/User`). The image is pinned at `JELLYFIN_TAG=12.1` in
`config/project.env`. Do not downgrade without re-running the setup script.

**4. A video whose filename starts with `Sample` is silently dropped.**
This is the single most expensive bug on this project. Jellyfin classifies a
video as an "extra" (a bonus clip that belongs to a film) when its filename
begins with `Sample`, `Trailer`, `Featurette`, `Behind the Scenes`, etc. An
extra with no parent film to attach to is **discarded with no error and no log
line**. Every demo film was originally named `Sample Reel NN …`, so eight of
nine films — and all six photos — vanished from a library that looked correctly
configured.

Proven on this box with byte-identical files in a single scan:

| Filename | Result |
|---|---|
| `Sample Probe One (2026).mp4` | **dropped** |
| `Trailer Probe Two (2026).mp4` | indexed |
| `Featurette Probe Three (2026).mp4` | indexed |
| `ZWample Reel Probe (2026).mp4` | indexed |

Rule: never begin a media filename with an extras keyword. `scripts/11-demo-library.sh`
now generates `Demo Reel NN` instead.

**5. A stale `migrations.xml` crashes Jellyfin 12 in a restart loop.**
The 10.x config directory contains `config/config/migrations.xml`; 12.1 reads it
and dies at every boot with:

```
System.InvalidOperationException: Sequence contains no elements
  JellyfinMigrationService.CheckFirstTimeRunOrMigration
```

Delete the stale artifact and restart:

```bash
sudo rm -f /srv/annualday/jellyfin/config/config/migrations.xml
docker restart ad_jellyfin
```

**6. The library API is half-missing in 12.1.** Only some paths exist:

| Call | Result |
|---|---|
| `GET /Library/VirtualFolders` | Works — returns a **bare JSON array**, not `{"Items":[…]}` |
| `POST /Library/Refresh` | Works — the only rescan trigger |
| `DELETE /Library/VirtualFolders?name=X` | Works (204) |
| `POST /Library/VirtualFolders/{id}/Refresh` | **404** |
| `POST /Library/VirtualFolders/{name}/Paths` | **404** |
| `GET /Library/MediaPaths` | **404** |

So library setup is create-and-delete, not patch-in-place, and a rescan is
always the blunt `POST /Library/Refresh`.

**7. This build does not index still images at all.** A library at
`/media/photos` holding valid PNGs and JPGs, created with `collectionType`
`photo` / `photos` / `homevideos` and `EnablePhotos` true, indexed **zero**
items every time and logged:

```
Library folder /media/photos is inaccessible or empty, skipping
```

The `photo`/`photos` collection type is also silently rewritten to `None` on
save. The upshot: there is **no Photos library**, by design. Photos live in
Nextcloud, which is what the cloud half of this box is for; `11-demo-library.sh`
uploads them there over WebDAV. Do not re-add a Jellyfin photos library — it
only ever produces an empty shelf.

**8. `AuthenticateByName` says `Value cannot be null. (Parameter 'request.App')`.**
Jellyfin 12.1 reads the client info (`App`, `Client`, `Device`, `Ver…`) from the
**`Authorization`** HTTP header, *not* from the JSON body and *not* from
`X-Emby-Authorization`. `scripts/10-jellyfin-setup.sh` sends it correctly:

```bash
AUTH_HEADER='Authorization: MediaBrowser Client="…", Device="…", DeviceId="…", Version="1.0"'
curl -X POST -H "$AUTH_HEADER" -H 'Content-Type: application/json' \
     -d '{"Username":"…","Pw":"…"}' http://127.0.0.1:8096/Users/AuthenticateByName
```

A body-only login returns HTTP 400 with a generic "Error processing request."
page — the log line above is the tell. The branching condition: `AuthByName` vs
`AuthenticateUser` (the other endpoint that takes a password but is for
interactive HTML logins). Use `System/Info/Public` to grab `Version` and expect
`12.x` to demand the header.

## The reverse-proxy gateway

Ports `8080` (Nextcloud), `8096` (Jellyfin) and `3001` (Uptime Kuma) are not
published by their own containers. They are published by the **`portal` nginx
container**, which reverse-proxies them and injects the "back to portal" badge.
The template is `portal/nginx.conf.in` and the generated file is
`portal/nginx.conf` — regenerate the latter with `bash scripts/09-portal.sh --render`,
never edit it by hand.

Two nginx behaviours cost real time here. Both are easy to reintroduce.

### `proxy_set_header` is not inherited once a `location` sets one

nginx does **not** merge `proxy_set_header` across levels. The moment a
`location` block contains a single `proxy_set_header`, every `proxy_set_header`
at the `server` level is **silently discarded** for that location.

That is what made Nextcloud return `HTTP 400` with

```json
{"error":"Trusted domain error.","code":15}
```

`proxy_set_header Connection "";` inside `location /` wiped out the server-level
`proxy_set_header Host $host;`, so nginx forwarded `Host: nextcloud`, which is
not a trusted domain. The decisive test: two identical blocks where one restates
`Host` inside the location (200) and one does not (400).

**Rule: if a `location` sets any `proxy_set_header`, it must set all of the ones
that matter.** All three gateway servers follow that now.

### `sub_filter` cannot see gzipped upstream HTML

The badge is injected with `sub_filter '</body>' …`. Originally it vanished
whenever the browser sent `Accept-Encoding: gzip`, because `gunzip on` does not
make `sub_filter` see plain markup. The fix is to ask the upstream for identity
encoding and gzip the filtered result ourselves:

```nginx
proxy_set_header Accept-Encoding "";
```

Verify the badge under both encodings:

```bash
curl -s http://127.0.0.1:8096/web/       | grep -c 'portal'
curl -s --compressed http://127.0.0.1:8096/web/ | grep -c 'portal'
```

### HTTP 502 on every app through the portal after a container restart

A plain `proxy_pass http://nextcloud:80;` makes nginx resolve the name **once,
at config load**, and pin that IP forever. Docker hands containers new IPs on
restart, so the gateway keeps dialing a dead address: the landing page and
`/health` work, but `/status.php`, `/health`, and `/status/annualday` all come
back `502` with `connect() failed (111: Connection refused)` in
`docker logs ad_portal`. Restoring a backup (which stops and starts the app
containers) is what first exposed this.

The fix lives in `portal/nginx.conf.in`: every gateway upstream now resolves
through Docker's embedded DNS at **request time**:

```nginx
resolver 127.0.0.11 valid=10s ipv6=off;

location / {
    set $ad_upstream nextcloud:80;
    proxy_pass  http://$ad_upstream;
    ...
```

So container IP churn no longer needs a reload. If the symptom appears anyway
(e.g. someone reverts `nginx.conf.in`), recover in three commands:

```bash
bash scripts/09-portal.sh --render          # regenerate from the template
docker exec ad_portal nginx -s reload
bash scripts/05-healthcheck.sh              # must turn green again
```

`restore.sh` reloads the portal automatically after restoring apps, and the
healthcheck's `kuma status page` probe is what catches the symptom on a
schedule.

### The badge is CSS-only on purpose

Nextcloud sends a nonce-based CSP for `script-src`/`strict-dynamic` but allows
`style-src 'self' 'unsafe-inline'`. So the badge is a plain `<a>` plus a
`<style>` block, with **no JavaScript** — an injected `<script>` would be
blocked, and one that relies on JS to render would be invisible. The link target
is `http://$host/`, so it works whether the visitor arrived by IP or by
`annualday.local`.

## Host and Docker traps

- **PHP `conf.d` is first-come first-served — the LAST file wins.** A tuning file
  named `99-something.ini` is silently overridden by the image's
  `opcache-recommended.ini`, because `o` sorts after `9`. That is how
  `opcache.jit=disable` in our file lost to `opcache.jit=1255` for a while. The
  fix: name it so it loads last (`zz-annualday-performance.ini`) and confirm with
  `docker exec ad_nextcloud php -i | grep -E 'opcache\.(jit|interned)'`.
  Measured effect of OPcache itself: an authenticated OCS call goes from
  **1.14 s (off) to 0.66 s (on)**.
- **`sed -i` breaks live bind mounts.** `sed -i` replaces the file's inode, so a
  container's `:ro` bind mount keeps pointing at the *old* inode and never sees
  the change. Fix: `docker restart` the container, or edit in place (truncate +
  write, e.g. Python `pathlib.write_text`) instead of `sed -i`.
- **`docker exec … tail /var/log/…` hangs forever** when the log is a symlink to
  `/dev/stdout`. Use `docker logs` instead.
- **`mem_limit` is not enforced on this host.** Docker reports *"Your kernel
  does not support memory limit capabilities or the cgroup is not mounted.
  Limitation discarded."* The values in `project.env` are documented intent, not
  enforced caps — so watch real usage with `docker stats`, and treat a runaway
  container as unbounded.
- **`sg docker -c '…'` is per-process.** Group membership does not persist
  between shell invocations, so wrap each non-root Docker session. Nested
  `sg docker -c` plus `docker exec -i` heredocs mangle stdin — write a helper
  file and copy it in, or base64-encode the payload.

## Nuclear options

In increasing order of damage:

```bash
# 1. Restart one container
docker restart ad_nextcloud

# 2. Restart everything
bash scripts/04-deploy.sh --recreate

# 3. Reset Jellyfin's library index only
docker exec ad_jellyfin rm -rf /config/data/library.db && docker restart ad_jellyfin

# 4. Rebuild containers, keep all data
bash scripts/04-deploy.sh --down-all && bash scripts/04-deploy.sh

# 5. Wipe and redeploy  (DESTROYS ALL DATA - back up first!)
sudo rm -rf /srv/annualday/nextcloud/* && bash scripts/02-setup-storage.sh && bash scripts/04-deploy.sh
```

> [!danger] Never do step 5 on exhibition day
> It destroys every photo, account, and library index. If a visitor has already
> uploaded something, that is gone. Back up first, or better, don't.

## Recovery from a dead SD card

The whole design assumes the OS can be rebuilt and `/srv/annualday` survives.

1. Re-flash a fresh card with the Debian 13 arm64 image
2. Copy `~/annualday-cloud` back (this repo — keep it in git, off the Pi)
3. Attach the USB drive; `/etc/fstab` was written by UUID so it mounts itself
4. `sudo bash scripts/00-bootstrap-root.sh --skip-casaos`
5. `bash scripts/02-setup-storage.sh && bash scripts/04-deploy.sh`
6. `docker exec -u www-data ad_nextcloud php occ maintenance:repair`

Photos, files, accounts, and library metadata all come back. Only the CasaOS
UI layout and Uptime Kuma's history need redoing.

> [!tip] Keep the project in git, on a second machine
> The SD card is the least reliable part of this build. `git init` in
> `~/annualday-cloud` (with `config/secrets.env` and `docker/.env` in
> `.gitignore` — they hold real passwords) and push it somewhere. Losing this
> folder means rewriting every script from memory.

## Related

- [[02-Installation-Guide]] — the command sequence
- [[04-Mobile-Demo-Guide]] — why you are not debugging on stage
- [[03-Security-and-Encryption]] — backups, which fix most of the above