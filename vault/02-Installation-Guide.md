---
title: Installation Guide
tags: [install, commands, docker]
date: 2026-10-01
---

# Step-by-Step Installation & Terminal Commands

Rebuild the whole showcase from a blank SD card. Every command below is real
and was run on this machine.

> [!danger] The one command that needs a password
> Script `00` is the only privileged step. Everything after it runs as your
> normal user. If you are scripting this unattended:
> ```bash
> echo 'YOUR_PASSWORD' | sudo -S -p '' bash scripts/00-bootstrap-root.sh
> ```

## Prerequisites

- Raspberry Pi 5, 16 GB+ microSD, Debian 13 (trixie) arm64 image flashed
- Ethernet connected during install (reliable; Wi-Fi is for visitors)
- The project directory on the Pi:
  ```bash
  mkdir -p ~/annualday-cloud/{config,docker,scripts,vault}
  # then copy the files from this repo into it
  ```

## 0. Bootstrap — the only sudo step

```bash
sudo bash scripts/00-bootstrap-root.sh
```

What it does, in order:

1. **Verifies the platform** — 64-bit `aarch64`, Pi model, RAM, storage, and
   warns if the SD card is the only storage
2. **Updates packages** — `apt-get update` then `full-upgrade`
   (`--force-confold` keeps your existing config files rather than prompting),
   then `autoremove` and `autoclean`
3. **Installs Docker CE + Compose v2** from Docker's official Debian repository
   for `trixie`, falling back to `get.docker.com` if the repo has no build for
   the release; enables `docker.service` at boot and adds your user to the
   `docker` group
4. **Installs CasaOS** from the official script and enables its units
5. **Caps the logs** — journald at 50 MB, Docker at 3 × 10 MB per container

Useful flags:

```bash
sudo bash scripts/00-bootstrap-root.sh --skip-casaos   # Docker only
sudo bash scripts/00-bootstrap-root.sh --no-upgrade    # don't touch packages
```

> [!warning] A kernel or firmware update may want a reboot
> `full-upgrade` on Debian trixie with RPi packages regularly updates the
> kernel and `raspi-firmware`. **The script never reboots for you** — a
> surprise reboot during a build is a bad afternoon. Check and reboot yourself:
> ```bash
> sudo reboot        # if /var/run/reboot-required exists or you just want to
> ```

### Why `full-upgrade` and not `upgrade`

`apt-get upgrade` refuses to install or remove packages, which leaves the
system half-transitioned when a dependency needs replacing. `full-upgrade` lets
dpkg remove obsolete packages — necessary after a Debian release transition.

## 1. Verify the platform

```bash
bash scripts/01-preflight-check.sh
```

Read-only. Eight sections: platform, memory, storage, Docker, CasaOS, network,
port conflicts, project files. Exits non-zero if anything blocks the
exhibition.

Expected output on this machine:

```
[PASS] 64-bit ARM (aarch64) - matches Docker arm64 images
[PASS] Hardware: Raspberry Pi 5 Model B Rev 1.1
[WARN] Only 4 GiB RAM (brief assumed 8 GB).
[WARN] Root filesystem is the SD card.
[WARN] Debian 13 (trixie) is newer than CasaOS officially targets.
```

## 2. Storage and secrets

```bash
bash scripts/02-setup-storage.sh
```

- Generates `config/secrets.env` (mode 600) with passwords from
  `openssl rand -hex 24` — Postgres, Redis, Nextcloud admin, Jellyfin admin
- Scans for an external USB drive; mounts it at `/srv/annualday` with a
  `nofail,noatime` fstab entry by UUID
- Creates the data tree and fixes ownership: Nextcloud's data and config
  directories to `33:33` (www-data), Jellyfin and Uptime Kuma to your user
- Enables `fstrim.timer` when the data root is SD, to slow the wear

Re-running never regenerates an existing password.

> [!danger] Membership of the `docker` group equals root
> `usermod -aG docker $USER` lets that user start a container with
> `/` mounted and read every file on the machine. On a personal Pi that is a
> reasonable convenience. Remove yourself if you prefer:
> ```bash
> sudo gpasswd -d "$USER" docker
> ```

## 3. Visitor Wi-Fi

The Pi hosts its **own** Wi-Fi network, so the demo needs no venue router and no
external internet. `wlan0` is an access point; `eth0` carries the internet and
the admin session.

```bash
bash scripts/03-wifi-hotspot.sh
```

| Setting | Value |
|---|---|
| SSID | `AnnualDay-Cloud` (`HOTSPOT_SSID` in `config/project.env`) |
| Password | `20262026` (default in `03-wifi-hotspot.sh`) |
| Pi address on the AP | `192.168.42.1/24` |
| Visitor leases | `192.168.42.10 – 192.168.42.120` (DHCP by dnsmasq) |

**The network is closed by design** — phones on the AP reach the Pi and nothing
else:

* The AP profile is `ipv4.method manual` with **no default route**
  (`ipv4.never-default yes`): the Pi never routes guest traffic upstream.
* `dnsmasq` serves DHCP **and local-only DNS** on `wlan0` (range above). DNS
  answers every name with `192.168.42.1`; there is no upstream resolver and no
  internet sharing. This is what triggers the Android/iOS captive-portal sheet
  and makes `annualday.local` resolve even when mobile data is on.
* `annualday-ap-fw.service` adds `FORWARD`-chain reject rules for
  `192.168.42.0/24`, so even accidental forwarding is refused.

```mermaid
flowchart LR
    P1[Visitor phone] -.joins.-> AP["AnnualDay-Cloud (Pi AP)<br/>192.168.42.x"]
    P2[Visitor phone] -.joins.-> AP
    AP --> G["portal nginx :80 / :8088<br/>landing page + reverse proxy"]
    G --> NC["Nextcloud :8080"]
    G --> JF["Jellyfin :8096"]
    G --> KU["Uptime Kuma :3001"]
    PI["Pi 5<br/>wlan0 = AP 192.168.42.1<br/>eth0 = internet 192.168.110.39"]
    PI -. "mDNS annualday.local" .-> AP
```

Visitors reach everything **by name** — `annualday.local` — published over mDNS
by avahi on the AP interface. iPhone/iPad cannot resolve `.local`, so the page
also shows `http://192.168.42.1:8088` and the QR codes encode that IP.

The default `03-wifi-hotspot.sh` mode is read-only: it verifies each service
answers on the AP address and prints the visitor card.

```bash
bash scripts/03-wifi-hotspot.sh --status     # connectivity + reachability report
sudo bash scripts/03-wifi-hotspot.sh --ap    # (re)create / ensure the AP profile
sudo bash scripts/03-wifi-hotspot.sh --teardown  # remove the AP, let NM re-pick
```

> [!note] What makes it survive a reboot
> 1. NetworkManager profile `annualday-ap` — `connection.autoconnect yes` with
>    `autoconnect-priority 500`, higher than any client profile (e.g. the old
>    `billabong`, priority 0), so the AP wins when the box boots.
> 2. `dnsmasq` — enabled; a service drop-in orders it after
>    `NetworkManager-wait-online` so it only binds once `wlan0` has its address.
> 3. `annualday-ap-fw.service` — a oneshot that installs the FORWARD rejects.

> [!tip] Venue that also has a router?
> Visitors can still join the venue Wi-Fi and use the wired address
> (`192.168.110.39`) — the portal is adaptive and shows whichever network is
> live. At a venue with **no** router, `AnnualDay-Cloud` alone is enough.

## 4. Deploy the stack

```bash
bash scripts/04-deploy.sh
```

1. Checks Docker, Compose, the data root, and free space (needs ~6 GB)
2. Merges `config/project.env` + `config/secrets.env` into `docker/.env`
3. Lints the compose file with `docker compose config`
4. Pulls images (~1.5 GB on a cold start)
5. `docker compose up -d`, including the optional `extras` profile
6. Waits up to 180 s for Postgres and Redis to pass their healthchecks and
   Nextcloud to answer `/status.php`
7. Runs first-run `occ` tuning: `backgroundjobs_mode=cron`,
   `db:add-missing-indices`, CLI URL

```bash
bash scripts/04-deploy.sh --recreate   # rebuild containers after a config change
bash scripts/04-deploy.sh --down       # stop, keep data
bash scripts/04-deploy.sh --down-all   # stop and delete containers and networks
```

### What gets started

| Container | Image | Purpose |
|---|---|---|
| `ad_db` | `postgres:16-alpine` | Nextcloud database |
| `ad_redis` | `redis:7-alpine` | File locking and caching |
| `ad_nextcloud` | `nextcloud:31-apache` | The private cloud |
| `ad_nextcloud_cron` | `nextcloud:31-apache` | `cron.php` every 5 minutes |
| `ad_jellyfin` | `jellyfin/jellyfin:12.1` | Media streaming |
| `ad_uptime_kuma` | `louislam/uptime-kuma:1` | Live status dashboard |
| `ad_portal` | `nginx:alpine` | Visitor welcome page, `:80` + `:8088` |

> [!warning] Jellyfin is pinned to 12.1, not 10.x
> 10.10.7 cannot complete its first-run wizard over the API — it fails with
> `Sequence contains no elements` when creating the first account, leaving a
> server that looks configured but has no users. 12.1 fixes this but changes
> the authentication header (see [[06-Runbook-Troubleshooting]]), so any script
> that talks to Jellyfin must use the `Authorization:` header.

## 5. Jellyfin first run (required)

```bash
bash scripts/10-jellyfin-setup.sh
```

A fresh Jellyfin container has **no configuration at all**. Left alone, the
first visitor to open `:8096` lands in a setup wizard, which is not a
demonstration. This script completes the wizard unattended, creates the admin
account, creates **three non-overlapping libraries** — `Films`
(`/media/films`), `Series` (`/media/series`) and `Music` (`/media/music`) — then
verifies playable items exist. There is deliberately **no Photos library**
(this Jellyfin build will not index still images; photos go to Nextcloud).

Visitor accounts are not created here. `scripts/04-deploy.sh` starts the
`provisioner` service, and the portal asks it for a new, unique Nextcloud +
Jellyfin login the first time a visitor taps **Get my account**.

Re-run it any time; it is idempotent.

## 5b. Uptime Kuma first run (required too)

```bash
bash scripts/12-uptime-kuma-setup.sh
```

The same problem, one port over. A fresh Uptime Kuma has **no user, no monitors
and no status page**, so a visitor who taps "Status" on the landing page is asked
to create an admin account — not a demonstration. This script creates the admin
account (password from `config/secrets.env`), adds a monitor for each part of the
visitor path — the portal, Nextcloud, Jellyfin and Kuma itself, all probed
**through the portal gateway** so a green row proves the whole chain — and
publishes a public status page at `/status/annualday`.

Two details worth knowing:

* The Nextcloud monitor must send `Host: annualday.local`. Nextcloud answers the
  internal name `portal:8080` with `400 Trusted domain error`, so a naive monitor
  shows the flagship service as permanently down.
* The landing tile and the `kuma.png` QR code point at the **status page**, never
  at Kuma's login screen. `config/project.env`'s `KUMA_STATUS_SLUG` is the single
  place that slug is defined.

Kuma has no supported REST API for first-run setup, so the script writes the rows
into its SQLite database and restarts it once. Re-running changes nothing.

## 6. The visitor portal and the name

```bash
# 1. publish annualday.local over mDNS
sudo hostnamectl set-hostname annualday
sudo cp portal/avahi-daemon.conf /etc/avahi/avahi-daemon.conf
sudo systemctl enable --now avahi-daemon
avahi-resolve -4 -n annualday.local          # must show the Wi-Fi address

# 2. render the page, generate the QR codes, start the container
bash scripts/09-portal.sh

# 3. confirm
bash scripts/09-portal.sh --check
```

Two details that are easy to get wrong and are handled by the scripts:

* Avahi advertises **every** interface including Docker bridges, so
  `annualday.local` can resolve to `172.18.0.1` — unreachable from a phone.
  `portal/avahi-daemon.conf` restricts it to `wlan0` and `lo`.
* Nextcloud rejects any `Host` it does not recognise with a 400, so
  `annualday.local` must be added to `trusted_domains`. `09-portal.sh` does this.

Full explanation in [[07-Visitor-Portal-and-Name]].

## 7. Verify

```bash
bash scripts/05-healthcheck.sh            # add --verbose for container memory
```

Probes every container, every HTTP endpoint, memory, disk, CPU temperature,
throttle flags, the Wi-Fi state, and whether `annualday.local` resolves to the
address visitors can actually reach. Prints `READY FOR DEMO` or `NOT READY`.
This is the script to run immediately before doors open.

## 8. Security hardening

```bash
bash scripts/06-security-hardening.sh
```

Share-link expiry, brute-force protection, background jobs, and **disabling**
server-side encryption. That last one is deliberate: the image ships no usable
encryption module, and leaving the flag on made every WebDAV upload fail with
HTTP 503. Details and the threat model in [[03-Security-and-Encryption]].

## 9. Thermal guard (this machine has no fan)

```bash
sudo bash scripts/thermal-guard.sh --install
```

Caps the CPU at 2.0 GHz above 82 °C and restores it below 76 °C, so the kernel
never throttles mid-demonstration. Rationale and measurements in
[[01-Architecture-and-Hardware#Cooling and power]].

## 10. Demo preparation

```bash
bash scripts/07-demo-mode.sh
```

Creates no fixed accounts. It checks that the `ad_provisioner` service is
healthy, that Jellyfin can read the media, warms the caches, probes a sample
clip, then prints the visitor card to hand out. Each visitor gets a unique
username + 4-digit PIN from the portal's **Get my account** button.

To wipe the visitor pool between sessions, run `bash scripts/07-demo-mode.sh
--reset` (or `bash scripts/16-guest-accounts.sh --purge`).

Optional but recommended: fill the Films grid with a real, legal catalog
(public-domain + Creative Commons films from archive.org — ~4.8 GB) before
`07`:

```bash
bash scripts/13-add-free-films.sh            # film pack; --series adds a TV season too
bash scripts/14-add-free-music.sh            # music: 30 CC songs into the Music tab
```

See [[08-Legal-Free-Film-Library]] for what it downloads and why it is legal.

## CasaOS

```bash
curl -fsSL https://casaos.io/script/install.sh | sudo bash
```

Run automatically by script `00`. Then open `http://192.168.110.39/` and create
the first user in the web UI. CasaOS serves its dashboard on 80/443 and is
**enabled at boot** by `00`:

```bash
systemctl is-enabled casaos casaos-app-management
```

> [!warning] Debian 13 is ahead of CasaOS
> CasaOS targets Debian 12, Ubuntu 22.04+, and Raspberry Pi OS. On trixie the
> install can refuse or install without its app store working. `00` detects a
> non-zero exit, warns, and points you at the fallback:
> ```bash
> cd ~/annualday-cloud/docker
> docker compose -f docker-compose.portainer.yml up -d   # UI on :9000
> ```
> **The showcase does not depend on CasaOS.** It is a dashboard, not a
> dependency — every service is managed by Docker Compose either way, so if
> CasaOS fails nothing else is affected.

To install CasaOS apps *through* CasaOS instead of Compose, use
**App Store → Install → Custom** and paste the image reference. Be aware this
creates a second, CasaOS-managed copy of a service; avoid running both.

## Adding the USB drive later

On a fresh box, format the drive and let the standard scripts build on it:

```bash
bash scripts/08-prepare-pendrive.sh                 # inspect - changes nothing
sudo bash scripts/08-prepare-pendrive.sh --format  # GPT + ext4 + fstab + mount
sudo bash scripts/02-setup-storage.sh              # rebuild the data tree
bash scripts/04-deploy.sh                          # containers reconnect
```

`--format` demands you type the device path to confirm, and refuses to
overwrite an existing signature without an extra typed `yes`.

**If the showcase is already running, the order matters.** The new drive mounts
*over* `/srv/annualday`, so the SD-card copy is hidden, not deleted — a naive
`rsync /srv/annualday/ /srv/annualday/` copies the (now empty) over-mounted drive
onto itself and looks like it worked while moving nothing. Park the SD copy
first (a rename is instant because it stays on the SD filesystem), then copy it
up onto the mounted drive:

```bash
sudo systemctl stop docker
sudo mv /srv/annualday /srv/annualday.sd-old        # park the SD copy
sudo bash scripts/08-prepare-pendrive.sh --format   # mounts the new drive here
sudo rsync -aAX /srv/annualday.sd-old/ /srv/annualday/
sudo rm -rf /srv/annualday.sd-old
sudo bash scripts/02-setup-storage.sh
bash scripts/04-deploy.sh
```

## Everything in one block

```bash
cd ~/annualday-cloud
sudo bash scripts/00-bootstrap-root.sh          # the only step needing a password
newgrp docker                                   # pick up the group membership

bash scripts/01-preflight-check.sh              # read-only audit of the hardware
bash scripts/02-setup-storage.sh                # data tree + generated secrets
sudo bash scripts/03-wifi-hotspot.sh            # verify Wi-Fi, print the demo card

bash scripts/04-deploy.sh                       # start the stack (7 containers)
bash scripts/10-jellyfin-setup.sh               # unattended Jellyfin first run
bash scripts/11-demo-library.sh                 # demo media + Nextcloud photos
bash scripts/13-add-free-films.sh               # legal free films (PD + CC, archive.org)
bash scripts/14-add-free-music.sh               # legal music (CC charts + album, archive.org)
bash scripts/12-uptime-kuma-setup.sh            # public status page (not the wizard)
bash scripts/09-portal.sh                       # render the page, QR codes, start it

sudo bash scripts/06-security-hardening.sh      # lock-down; encryption ON (master key)
bash scripts/17-privacy-hardening.sh           # firewall, isolation, privacy, brute-force limits
sudo bash scripts/thermal-guard.sh --install
bash scripts/07-demo-mode.sh                    # provisioner check + warm caches

bash scripts/05-healthcheck.sh                  # must print READY FOR DEMO
```

## Undo

```bash
bash scripts/04-deploy.sh --down-all           # remove containers and networks
sudo rm -f /etc/apt/sources.list.d/docker.list
sudo apt-get purge docker-ce docker-ce-cli containerd.io
sudo rm -rf ~/annualday-cloud                   # also destroys all data
```

## Related

- [[01-Architecture-and-Hardware]] — what the hardware can and cannot do
- [[03-Security-and-Encryption]] — why each hardening step exists
- [[06-Runbook-Troubleshooting]] — when a step fails