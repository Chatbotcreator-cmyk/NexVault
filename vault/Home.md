---
title: NexVault - Home
tags: [nexvault, annualday, showcase, homelab, pi5]
date: 2026-10-01
status: active
---

# NexVault

**Your cloud. Your control.** · Annual Day 2026 showcase

> [!info] What this vault is
> Operating manual for the **Self-Hosted Family Private Cloud** built on a
> Raspberry Pi 5. Every command in here was executed on the real machine, and
> every number was measured from it — not copied from a spec sheet.

## Start here

| Doc | What it covers |
|---|---|
| [[01-Architecture-and-Hardware]] | The hardware, measured performance, and the design decisions |
| [[02-Installation-Guide]] | Exact command sequence to rebuild this from a blank SD card |
| [[03-Security-and-Encryption]] | Threat model, encryption at rest, firewall, privacy and brute-force limits |
| [[04-Mobile-Demo-Guide]] | Script for running the live visitor demonstration |
| [[05-Cost-Savings-and-Daily-Use]] | Money maths, and how the family uses it day to day |
| [[06-Runbook-Troubleshooting]] | Failure modes and fixes, ordered by likelihood |
| [[07-Visitor-Portal-and-Name]] | What visitors actually type: the IP, the `.local` name, the portal, the QR codes |
| [[08-Legal-Free-Film-Library]] | How the Films grid + Music tab are filled: legal free movies and songs (public-domain + Creative Commons), why not MovieBox/Spotify-rip |

> [!abstract] A visitor's entire experience
> Join the Wi-Fi already in the room → open **`http://192.168.42.1`** (no
> port) → tap **Get my account** → Files, Films or Status. `annualday.local`
> also works on Android and laptops. Start at [[07-Visitor-Portal-and-Name]].

## One-paragraph pitch

A single ₹X-worth computer in a cupboard replaces a monthly cloud subscription,
gives every family member their own login with their own files, and streams
films to any phone over the house Wi-Fi. Nothing is sold, nothing is
advertised, nothing leaves the building.

## The numbers that matter on demo day

| Question | Answer |
|---|---|
| How long does a reboot take to a working cloud? | ~2 min (see [[06-Runbook-Troubleshooting#Reboot-to-cloud-in-under-two-minutes]]) |
| Can a phone stream a film? | Yes, at 720p/1080p (see [[01-Architecture-and-Hardware#Measured performance]]) |
| What breaks most often? | Nothing has broken. The known risks are all in [[06-Runbook-Troubleshooting]] |
| Where does the data live? | `/srv/annualday` on the USB drive (SD until then) |

## Project layout on disk

```
~/annualday-cloud/
├── config/
│   ├── project.env      # non-secret settings — ports, paths, tags
│   └── secrets.env      # generated passwords — mode 600, never commit
├── docker/
│   ├── docker-compose.yml
│   └── docker-compose.portainer.yml   # fallback dashboard if CasaOS refuses
├── scripts/
│   ├── 00-bootstrap-root.sh   # apt, Docker, CasaOS       (needs sudo)
│   ├── 01-preflight-check.sh  # read-only audit
│   ├── 02-setup-storage.sh    # data tree + secrets
│   ├── 03-wifi-hotspot.sh     # verify visitor Wi-Fi      (needs sudo)
│   ├── 04-deploy.sh           # start the stack
│   ├── 05-healthcheck.sh      # verify before doors open
│   ├── 06-security-hardening.sh
│   ├── 07-demo-mode.sh        # provisioner check + warm caches
│   ├── 08-prepare-pendrive.sh # add the USB drive later
│   ├── 09-portal.sh           # visitor page, QR codes, mDNS name
│   ├── 10-jellyfin-setup.sh   # unattended Jellyfin first run
│   ├── 11-demo-library.sh     # demo films/series/music; photos -> Nextcloud
│   ├── 12-uptime-kuma-setup.sh # public status page + monitors (not the wizard)
│   ├── 13-add-free-films.sh    # legal free films (PD + CC) from archive.org
│   ├── 14-add-free-music.sh    # legal music: CC charts + albums into Jellyfin
│   ├── backup.sh               # nightly snapshot (have --install / --status)
│   ├── restore.sh              # the supported way to get data back (--dry-run first)
│   └── thermal-guard.sh       # cap the CPU before throttling
├── portal/
│   ├── avahi-daemon.conf      # mDNS: makes annualday.local resolve
│   ├── index.html.in          # page TEMPLATE (edit this)
│   ├── index.html             # GENERATED - do not edit
│   ├── nginx.conf.in          # TEMPLATE (edit this)
│   └── qr/                    # GENERATED QR codes
└── vault/                     # this Obsidian vault
```

## Quick command reference

```bash
cd ~/annualday-cloud

bash scripts/05-healthcheck.sh     # "is it ready to demo?"
bash scripts/07-demo-mode.sh       # prep + print the visitor card
bash scripts/09-portal.sh --check  # is the landing page + name working?
bash scripts/04-deploy.sh          # start/stop the stack

sudo bash scripts/backup.sh --install   # one time: nightly 02:30 timer
bash scripts/backup.sh --status         # scheduled? last run?
sudo bash scripts/restore.sh --list     # what backups exist?
sudo bash scripts/restore.sh --dry-run  # show the restore plan, change nothing
```

> [!warning] Known deviation from the original brief
> The brief asked for **8 GB RAM** and an **external SSD**. This machine has
> **4 GB RAM** and **no external drive yet**. Both are handled and documented
> rather than ignored — see [[01-Architecture-and-Hardware#Deviations-From-The-Brief]].