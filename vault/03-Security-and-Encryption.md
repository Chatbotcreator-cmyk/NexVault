---
title: Security and Encryption
tags: [security, encryption, nextcloud, threat-model]
date: 2026-10-07
---

# Security & Multi-User Access

> [!important] The honest version first
> This box is **plain HTTP on a shared Wi-Fi network**. Files are now
> **encrypted at rest** (Nextcloud server-side encryption, AES-256, master key -
> see [[#Layer 3 — Server-side encryption (ON since 11 Dec 2026)]]), but the key
> lives on the same Pi, so someone holding the Pi itself can still get in.
> Encryption protects a copied data folder or a pulled storage drive.
>
> The controls that matter most on this machine: the **closed, client-isolated
> Wi-Fi**, the **host firewall**, **per-visitor accounts that cannot see each
> other**, **brute-force limits on the 4-digit PINs**, and **backups**.
> All of it is applied by `scripts/17-privacy-hardening.sh` and checked by
> `scripts/05-healthcheck.sh` ("Security & privacy").

## Threat model

Who are we defending against? A different answer for each row means a different
set of controls.

| Threat | Control that addresses it | Strength |
|---|---|---|
| Visitor on the same Wi-Fi attacks another visitor's phone | AP client isolation: phones cannot reach each other | Good |
| Visitor on the same Wi-Fi sniffs another visitor's login | WPA2 with a public password + plain HTTP - see [[#Layer 7 — Transport]] | **Weak** |
| Visitor guesses another visitor's 4-digit PIN | Usernames hidden; per-device Nextcloud throttle; Wi-Fi-wide budget of 30 password attempts/min; Jellyfin lockout after 10 | Good for an exhibition |
| Visitor logs into the Pi itself (SSH) | Firewall: visitor Wi-Fi can reach DHCP/DNS/web only; fail2ban on the wired side | Good |
| Visitor opens the Uptime Kuma admin panel | Gateway returns 403 for admin pages on the visitor Wi-Fi | Good |
| Visitor finds an open share link hours later | Links expire after 1 day, enforced by config | Good |
| Family member A opens family member B's files | Per-user accounts, per-user passwords, ACLs | Good |
| A visitor reaches Postgres or Redis | `backend` bridge is `internal: true` — no route | Good |
| Attack from the internet | No port forwarding; the visitor AP is a closed subnet with no route out | Good |
| Disk fails or is wiped | Backups — the control that actually matters | See [[#Backups]] |
| Data folder or USB drive is copied | Nextcloud server-side encryption (AES-256-CTR, master key) | Good (key is on the Pi) |
| Whole Pi is stolen | Filesystem encryption (LUKS) | Strong (not enabled here) |
| Malware in an uploaded file | No antivirus installed | **None** |

## Layer 1 — Network isolation (the real control)

The Pi hosts its **own closed access point**. `wlan0` runs `AnnualDay-Cloud` at
`192.168.42.1/24` — the network visitors join. `eth0` (`192.168.110.39/24`)
separately carries the internet and the admin session. The two are not bridged.

The AP is closed by construction:

- The AP profile is `ipv4.method manual` with `ipv4.never-default yes` — **no
  default route**, so the Pi never routes guest traffic upstream.
- `dnsmasq` serves DHCP plus **local-only DNS** on `wlan0` — every name answers
  `192.168.42.1`, with no upstream resolver and no forwarding.
- `annualday-ap-fw.service` installs `FORWARD`-chain reject rules for
  `192.168.42.0/24`.

A visitor on `AnnualDay-Cloud` therefore reaches the portal and its apps, and
nothing else — not the internet, not `eth0`, not the backend database.

```mermaid
flowchart LR
    V["Visitor phone<br/>AnnualDay-Cloud AP"] -->|"same subnet"| W["wlan0 AP<br/>192.168.42.1/24"]
    W --> P["portal nginx<br/>:80 / :8088<br/>gateway + badge"]
    P --> NC[Nextcloud :8080]
    P --> JF[Jellyfin :8096]
    P --> KU[Uptime Kuma :3001]
    NC -.->|"no route exists"| B["backend bridge<br/>172.19.0.0/16 · internal: true"]
    B --> DB[(Postgres)]
    B --> RD[(Redis)]
    E["eth0 192.168.110.39/24<br/>internet + admin - not bridged"] -.- X["no route to 192.168.42.0/24"]
```

- `backend` is declared `internal: true`. Postgres (5432) and Redis (6379) have
  **no gateway**, so they are unreachable from the visitor AP even though
  Nextcloud can reach them.
- The AP subnet has no route to `eth0` and is FORWARD-rejected, so "no internet"
  on a visitor phone is the designed state, not a fault.
- `eth0` is how the operator reaches the box; nothing is port-forwarded to the
  WAN, so the machine is not an exposed server either.

```bash
# Confirm the database is not exposed on the visitor network:
ss -tlnp | grep -E '5432|6379'      # expect: no rows
docker inspect ad_db --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}'
# expect only "backend"
# Confirm the AP subnet cannot be forwarded:
sudo iptables -S FORWARD | grep 192.168.42   # expect two REJECT rules
```

> [!warning] The visitor AP is a shared-trust zone
> Everyone on `AnnualDay-Cloud` is one hop from everyone else and shares the
> password `20262026`. The subnet is closed to the internet, but it is
> **not** client-isolated — one visitor can see another's traffic on the AP. AP
> client isolation (`ap_isolate`) or a WireGuard tunnel is the upgrade path for
> a real deployment.

## Layer 2 — Per-user accounts

Each family member gets a real Nextcloud account with their own password. There
is no shared login, so permissions follow the person, not the device.

```bash
# Create a user from the host
docker exec -u www-data ad_nextcloud php occ user:add \
  --password-from-env --display-name="Dad" dad
# (with NC_PASSWORD in the environment)

# List everyone
docker exec -u www-data ad_nextcloud php occ user:list
```

Admin passwords are generated with `openssl rand -hex 24` into
`config/secrets.env` (mode 600), never typed into a shell history file:

```bash
grep NEXTCLOUD_ADMIN config/secrets.env     # don't paste this output anywhere
```

> [!note] Visitor accounts are isolated by design
> Each visitor taps **Get my account** on the portal. The provisioner creates a
> `mango42`-style Nextcloud user (memorable word + number) with a unique 4-digit PIN, seeds a private folder,
> and creates the matching Jellyfin user. Two visitors never share a username,
> a PIN, or a home folder — and the portal never logs a PIN to disk. Real family
> accounts stay separate from this disposable pool and are never touched by
> `scripts/16-guest-accounts.sh`.

## Layer 3 — Server-side encryption (ON since 11 Dec 2026)

```bash
docker exec -u www-data ad_nextcloud php occ encryption:status   # want: enabled: true, defaultModule: OC_DEFAULT_MODULE
```

Master-key mode, binary encoding, AES-256-CTR. Every file a visitor uploads is
stored as ciphertext (`HBEGIN:oc_encryption_module...` on disk).

**Why it was off before:** an earlier build set the encryption *flag* without
enabling the encryption *app*, so there was no module and every WebDAV upload
returned HTTP 503. `scripts/06-security-hardening.sh` now enables the app, the
default module and the flag together, and the healthcheck warns if the flag is
ever on without a module.

**Cost, measured on the Pi 5:** uploads and downloads through the web UI are
unchanged (~0.3 s for 3 MB). Each *password login* takes ~5 s instead of ~2 s,
because the master key is unlocked at login. Visitors never see this:
"Open my files" uses a session the provisioner prepared in the background.
Only typing the ID/PIN into the Nextcloud tile by hand waits ~5 s.

**Never lose the key:** restoring needs BOTH `nextcloud/data` (it holds
`files_encryption/`) and `nextcloud/config/config.php` (its `secret`).
`scripts/backup.sh` copies both. Do not run `occ encryption:disable` on a box
with encrypted files - use `occ encryption:decrypt-all` first.

## Layer 4 — Encrypted volume for the drive

This is the control that survives the Pi being stolen, because the key never
reaches the disk:

```bash
# If you want theft-resistant storage, encrypt the USB drive.
# DESTRUCTIVE - destroys existing data. Requires confirmation.
sudo cryptsetup luksFormat /dev/sdX1
sudo cryptsetup open /dev/sdX1 annualday_crypt
sudo mkfs.ext4 /dev/mapper/annualday_crypt
# then add to /etc/crypttab:  annualday_crypt  UUID=<uuid>  none  luks
```

For an exhibition machine on a table this is usually overkill; for a drive that
lives in a bag or a drawer it is worth ten minutes. It is not enabled on this
build, and the vault says so rather than implying otherwise.

## Layer 5 — Share-link hygiene

Applied by `06-security-hardening.sh` and worth repeating out loud on stage.
Verified on this box:

| Setting | Value | Meaning |
|---|---|---|
| `shareapi_expire_date_enforced` | `1` | Expiry cannot be turned off by the sharer |
| `shareapi_default_expire_date` | `+1 day` | A link handed out today dies tomorrow |
| `shareapi_enforce_links_api` | `1` | Enforced via the API too, not just the UI |
| `files outgoing_server2server_share_enabled` | `false` | No federation out |
| `files incoming_server2server_share_enabled` | `false` | No federation in |

A link handed to a visitor at 10:00 stops working the next day, even if the
phone keeps the URL in its history.

## Layer 6 — Brute-force protection

Nextcloud throttles failed logins per IP. Verified rather than assumed:

```bash
docker exec -u www-data ad_nextcloud php occ config:system:get bruteForce.protection.enabled
# -> true
```

Do **not** demo by guessing passwords — the throttle locks the source IP. On a
shared Wi-Fi that is the venue gateway, and you can lock out the room.

## Layer 7 — Transport

Everything is **plain HTTP on the local network**. No TLS.

That is a deliberate trade-off for the demo: a self-signed certificate makes
both Android and iOS show a scary interstitial that needs tapping, and a visitor
tapping through a security warning undercuts the entire message. The honest
statement is that the LAN is trusted and nothing here is exposed to the
internet.

> [!warning] Plain HTTP means credentials are not confidential on the wire
> Anyone who can capture traffic on the visitor AP `AnnualDay-Cloud` can read a
> login. The subnet is closed to the internet but is not client-isolated, so
> that is a real risk. Each visitor's 4-digit PIN is shown on their own screen
> and is sniffable on the shared AP; that is acceptable only because these are
> disposable showcase accounts. Never log into a real account over this link.

For a permanent install, terminate TLS properly:

```bash
sudo apt-get install -y certbot
sudo apt-get install -y nginx                      # proxy :8080 and :8096
# sudo certbot --nginx -d cloud.example.com
```

WireGuard is the better long-term answer for remote access — the client
encrypts end to end, so the server never terminates anything:

```bash
sudo apt-get install -y wireguard
sudo wg-quick up wg0    # clients bring their own keys
```

## What this does not protect against

State these plainly when asked by a sharp visitor:

- **Root on the Pi.** Anyone who can run `docker exec` can read everything.
  Container isolation is not a security boundary against the host
  administrator — and membership of the `docker` group *is* root.
- **Physical access to the disk.** Encryption is off, so `/srv/annualday` is
  readable on any machine that mounts the SD card or USB drive. LUKS (Layer 4)
  is the fix.
- **Filenames and metadata.** Always in the clear, regardless of SSE.
- **Wire snooping.** Everything is HTTP on a shared Wi-Fi (Layer 7).
- **Malware.** Nothing here scans uploads. Visitors can upload to their own
  private folder by design, so treat the guest pool as untrusted: wipe it with
  `scripts/16-guest-accounts.sh --purge` after the event.
- **No antivirus, no intrusion detection.** Out of scope for a LAN showcase.
  Say so.

> [!tip] How to phrase it on stage
> "The database is on an internal Docker network with no route out, so a phone
> on this Wi-Fi can reach the apps and nothing underneath them. Accounts are
> per-person, and share links expire after a day. Disk encryption isn't on here
> because that's a different control for a different threat — and on a demo box
> it buys less than backups do."
>
> That answer is honest, specific, and demonstrates more understanding than
> "it's encrypted" — which is exactly what an interviewer is listening for.

## Backups

Encryption without backups is just encrypted data loss; here, backups are the
only thing standing between a corrupted SD card and a lost demo.

```bash
sudo bash scripts/backup.sh --install     # nightly 02:30 systemd timer (one time)
bash scripts/backup.sh --status           # is it scheduled? when did it last run?
sudo bash scripts/backup.sh               # run a backup right now (needs root)
bash scripts/backup.sh --verify           # newest backup sane? run with sudo
sudo bash scripts/restore.sh --list       # list backups, sizes, ages
sudo bash scripts/restore.sh --dry-run    # show the restore plan, change nothing
```

The timer is a systemd-shaped cron with one property that matters on a demo Pi:
`Persistent=true`. If the box is powered off at 02:30, the backup still runs
shortly after the next boot — a machine that is only switched on for the event
is never left unprotected by a missed window. It runs as **root** because
Nextcloud's `data` is owned by `www-data`.

What a stamped backup in `/srv/annualday/backups/` contains:

1. `db.sql` — `pg_dump --clean` of the Nextcloud database (plain SQL)
2. `nextcloud/config` — instance id, secret and encryption keys
3. `nextcloud/data` — user files (encryption is off, so these are plain files)
4. `jellyfin/config` — users, libraries, watch state
5. `uptime-kuma/data` — monitors and the public status page
6. `secrets/…` — `secrets.env` plus the encryption master/recovery keys
7. `MANIFEST.txt` — what produced it and when

Prune is 14 days by default (`--keep N`). One honest limitation: without
`OFFSITE_DEST` set, the backup sits on the same drive as the data — it protects
against accidental deletion, not a dead SD card. Set `OFFSITE_DEST` once a
second drive exists (the script prints the hint every run).

Restoring is the part people skip, so there is `scripts/restore.sh`: it stops
the app containers, restores the database (`psql` on `db.sql`), mirrors the
config dirs, merges `nextcloud/data` (an extra/renamed file on disk is never
deleted), starts everything again, reloads the portal gateway and runs
`occ maintenance:repair`. It requires a typed `RESTORE` unless you pass `--yes`.

**Rehearse it.** A backup you have never restored is a hope, not a backup. On
this box the rehearsal is what first produced `502` on every app through the
portal — nginx had pinned the apps' old IPs when the restore restarted them.
That failure is now fixed in `portal/nginx.conf.in` (Docker-DNS `resolver` + a
variable `proxy_pass`), `restore.sh` reloads the portal on purpose, and the
healthcheck monitors the gateway for exactly that symptom.

## Pre-demo security sweep

```bash
bash scripts/05-healthcheck.sh --verbose
bash scripts/06-security-hardening.sh
docker exec -u www-data ad_nextcloud php occ status        # maintenance: false
docker exec -u www-data ad_nextcloud php occ security:certificates
docker exec -u www-data ad_nextcloud php occ encryption:status   # want enabled: false
docker exec ad_jellyfin test -r /media && echo "jellyfin reads media"
```

Related: [[04-Mobile-Demo-Guide]] · [[06-Runbook-Troubleshooting]]
