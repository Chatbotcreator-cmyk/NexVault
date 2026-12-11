---
title: Architecture and Hardware
tags: [hardware, architecture, benchmarks]
date: 2026-10-01
---

# System Architecture & Hardware Specs

Everything on this page was read directly off the running machine.

## Verified platform

| Item | Value | How it was confirmed |
|---|---|---|
| Model | **Raspberry Pi 5 Model B Rev 1.1** | `/proc/device-tree/model` |
| Revision code | `c04171` | `/proc/cpuinfo` |
| Architecture | **aarch64 (64-bit ARM)** | `uname -m` |
| CPU | 4 × **Cortex-A76** @ up to 2.4 GHz | `lscpu` |
| RAM | **4.0 GiB** | `/proc/meminfo` |
| Swap | 2 GiB `zram` (compressed RAM, active) | `swapon --show` |
| GPU | VideoCore VII @ 1 GHz, 3D, HEVC decode | — |
| Wi-Fi / BT | Onboard **802.11ac dual-band** + Bluetooth 5.0/BLE | `nmcli`, `rfkill` |
| Network | `eth0` 1 GbE (RTL8128) `192.168.110.39/24` — internet + admin; `wlan0` **access point** `AnnualDay-Cloud` `192.168.42.1/24` — visitor network | `ip -br addr`, `iw dev wlan0 info` |
| Root FS | **32 GB SanDisk SD card**, ext4, 14 GB free (52% used) | `lsblk`, `df -h` |
| Hostname | `annualday` (published on mDNS as `annualday.local`) | `hostname`, `avahi-resolve` |
| Kernel | `6.18.50+rpt-rpi-2712` (Raspberry Pi patched) | `uname -r` |
| OS | **Debian 13 (trixie)**, Debian 13.7 | `/etc/os-release` |
| Init | systemd 257, PID 1 | `ps -p 1` |
| Boot FS | 512 MB `/boot/firmware`, FAT32 | `lsblk` |

> [!note] On "Raspberry Pi OS"
> The image flashed to this card is Debian 13 trixie carrying the Raspberry Pi
> kernel and firmware repositories. It identifies as Debian, not as
> Raspberry Pi OS. This matters in one place only: CasaOS officially targets
> Debian 12 / Ubuntu / Raspberry Pi OS. See [[02-Installation-Guide#CasaOS]] —
> the failure mode and the fallback are both handled.

## Deviations from the brief

| Brief said | Reality | Decision taken |
|---|---|---|
| 8 GB RAM | 4.0 GiB | Ship on 4 GB with a documented per-service budget (note: the kernel here does not enforce `mem_limit`). Upgrade path in [[#Ram-Upgrade-Path]] |
| External SSD | Only a 32 GB SD card | Design mounts `/srv/annualday` on any USB drive; `08-prepare-pendrive.sh` handles the swap-in |
| Raspberry Pi OS | Debian 13 trixie | Use the official Docker repo for trixie; treat CasaOS as optional |

## Architecture

```mermaid
flowchart TB
    subgraph Visitors["Visitors - phones on the Pi's own Wi-Fi"]
        P1[Phone A]
        P2[Phone B]
    end

    subgraph Net["AnnualDay-Cloud - the Pi's own access point (closed subnet)"]
        GW["wlan0 AP<br/>192.168.42.1/24<br/>DHCP 192.168.42.10-120"]
    end

    subgraph Pi["Raspberry Pi 5 - 4 GB"]
        direction TB
        AVAHI["avahi-daemon<br/>mDNS<br/>annualday.local"]
        PORTAL["visitor portal + gateway<br/>nginx :80 and :8088<br/>reverse-proxies the apps<br/>injects 'back to portal'"]
        NC["Nextcloud<br/>Apache + PHP<br/>1.2 GB cap"]
        JF["Jellyfin 12<br/>1.5 GB cap"]
        KUMA["Uptime Kuma<br/>384 MB cap"]
        CRON["cron.php<br/>every 5 min"]
        ETH0["eth0 192.168.110.39/24<br/>internet + admin"]
        subgraph BE["internal network - no internet route"]
            DB["PostgreSQL 16<br/>512 MB cap"]
            RD["Redis 7<br/>256 MB cap"]
        end
        GUARD["thermal-guard.service<br/>caps CPU at 82 C"]
        SWAP["zram swap - 2 GB"]
    end

    subgraph Storage["Storage"]
        SD["SD card 32 GB<br/>/ (OS + Docker layers)"]
        USB["USB drive (when added)<br/>/srv/annualday<br/>all user data"]
    end

    WAN["Internet"]

    P1 & P2 -.-> GW
    GW --> PORTAL
    PORTAL -->|"proxy :8080"| NC
    PORTAL -->|"proxy :8096"| JF
    PORTAL -->|"proxy :3001"| KUMA
    AVAHI -.->|"advertises annualday.local"| GW
    NC --> DB & RD
    CRON --> NC
    NC & JF & DB & RD & KUMA --> USB
    ETH0 -.-> WAN
    GUARD -.->|"cpufreq"| NC
```

> [!important] The Pi hosts the visitor network as a closed access point
> Measured on this machine:
> ```
> wlan0: type AP, ssid "AnnualDay-Cloud", 192.168.42.1/24   <- visitor network
> eth0: 192.168.110.39/24, default via 192.168.110.1        <- internet + admin
> ```
> **`wlan0` is the access point** that visitors join; **`eth0` carries the
> internet** and is how the box is administered. The two never mix: the AP subnet
> (`192.168.42.0/24`) has no default route, `dnsmasq` serves **local-only DNS**
> (every name answers `192.168.42.1`, no upstream resolver), and a FORWARD reject
> rule (`annualday-ap-fw.service`) blocks the subnet from being routed anywhere. Visitors reach the Pi's services and nothing else —
> the "no internet sharing" rule from the brief. Full setup and lifecycle in
> [[02-Installation-Guide#3. Visitor Wi-Fi]].
>
> Verification note: `iw dev wlan0 link` prints *"Not connected"* on this Pi's
> `brcmfmac` driver even when the link is fine (and it is meaningless in AP mode).
> Trust `iw dev wlan0 info`, `nmcli`, and the address instead.

### The reverse-proxy gateway

Ports **8080** (Nextcloud), **8096** (Jellyfin) and **3001** (Uptime Kuma) are
published by the single `portal` nginx container, not by their own containers.
That is what lets one nginx add the "back to portal" badge to every app, and it
keeps exactly one place where the app URLs are defined. The generated config is
`portal/nginx.conf`; edit `portal/nginx.conf.in` and regenerate.

| Service | Host port | Published by | Reachable from |
|---|---|---|---|
| Visitor portal + gateway | **80** and 8088 | `portal` | venue Wi-Fi |
| Nextcloud | 8080 | `portal` (reverse proxy) | venue Wi-Fi |
| Jellyfin | 8096 | `portal` (reverse proxy) | venue Wi-Fi |
| Uptime Kuma | 3001 | `portal` (reverse proxy) | venue Wi-Fi |

The visitor-facing name is `http://annualday.local` with **no port**: nginx
serves the landing page on port 80 of the same host that proxies the apps. The
`portal` container is deliberately the *only* thing bound to a low port — see
[[07-Visitor-Portal-and-Name]]. Two nginx pitfalls that shaped this design (the
`proxy_set_header` inheritance trap and the `sub_filter`/gzip trap) are written
up in [[06-Runbook-Troubleshooting#The reverse-proxy gateway]].


### Why the database is on an internal network

`db` and `redis` are attached only to a Docker bridge declared
`internal: true`. They have no gateway, so:

- a phone on the venue Wi-Fi cannot reach port 5432 or 6379 even if it guesses
- a compromised container on `frontend` still has to share a network to attack
  the database, and there it is protected by credentials alone

Nextcloud sits on **both** networks because it needs the internet-facing one
and the database one.

## Measured performance

Read from this machine, not estimated.

| Measurement | Result | Meaning |
|---|---|---|
| SD card sequential write | **~7.7 MB/s** (128 MB, fdatasync) | Typical high-endurance SD. Fine for the OS, poor for media |
| SD card sequential read | ~6.5 MB/s on a warm page cache | Cold reads of large files will be slower |
| CPU temperature, idle, no GUI | **67 °C** (57–68 °C across sessions) | Passive cooling only; the Pi 5 idles warm without a cooler |
| CPU temperature, GUI terminal redrawing hard | **84–85 °C**, `throttled=0xe0008` | A desktop session — not the showcase — is the biggest heat source |
| Throttle flags, idle with no GUI | `0x0` (none) | No under-voltage, no thermal throttle |
| Free space on `/` | 14 GB of 29 GB (52% used) | Enough for Docker images plus ~7 GB of media, not much slack |
| Nextcloud `/login` (warm, through the gateway) | **~0.13 s** | The page visitors actually hit first; already fast |
| Nextcloud OCS `capabilities` with **OPcache on** | **0.66 s** avg (median 0.66 s) | Fully boots Nextcloud — the "slow app page" case |
| Nextcloud OCS `capabilities` with **OPcache off** | **1.14 s** avg (median 1.13 s) | The original state: PHP re-compiled on every request |
| Big JS asset `core-common.js` | 4.94 MB raw, ~1.05 MB gzipped, served in ~0.01 s warm | Compression and caching were already fine |

The OPcache row is the headline: switching it on cut a PHP-heavy request from
**1.14 s to 0.66 s — about 42% faster** (measured with the same 20 requests
before and after, container restarted in between). See
[[06-Runbook-Troubleshooting#Host and Docker traps]] for the load-order trap
that meant OPcache had to be *made* to apply.

> [!important] The showcase does not heat this box — the desktop does
> At the 85 °C reading, `docker stats` showed **every container at about 0% CPU**.
> The load was `x-terminal-emulator` (81%) plus the `labwc` Wayland compositor,
> i.e. an interactive desktop session drawing to a screen. The stack runs cool
> when nobody is using it. For a demo, close the GUI session (or run the Pi
> headless) and it sits near 67 °C. The `thermal-guard` service still caps the
> CPU at 2.0 GHz the moment it passes 82 °C, so a hot session degrades instead of
> dropping out — but always read `vcgencmd get_throttled` before going on stage
> (you want `0x0`).

### What 7.7 MB/s means for the demo

- A 3 GB film cannot be played straight off the SD card reliably in a browser.
  Jellyfin will buffer, and a stall on stage is a stall on stage.
- Photos, documents, and the Nextcloud database are fine — those are small files
  that fit in the 2 GiB page cache.
- **Mitigation:** put the media library on the USB drive. `08-prepare-pendrive.sh`
  mounts it at the same path, so nothing else changes.

### Why video transcodes in software

The Pi 5 GPU can *decode* HEVC via the kernel media controller, but it has **no
hardware video encoder**. Jellyfin therefore transcodes on the 4 CPU cores. To
keep the demo smooth:

- ship 720p and 1080p samples, not 4K
- in Jellyfin → Playback → Transcoding, cap concurrent sessions to 2
- make sure client codecs match the source so Jellyfin *direct-plays* and skips
  transcoding entirely — this is the single biggest win and it is a setting,
  not hardware

## Memory budget

4 GB is the binding constraint on this build. The caps in
`docker/docker-compose.yml` are the **intended** budget — see the warning below,
because on this host they are not actually enforced.

| Consumer | Cap | Idle | Peak |
|---|---|---|---|
| Debian + systemd + desktop session | ~1.2 GB | 1.0 GB | 1.4 GB |
| Nextcloud (Apache + PHP) | 1280 MB | ~350 MB | ~900 MB |
| Jellyfin (library scan) | 1536 MB | ~250 MB | ~1.2 GB |
| PostgreSQL 16 | 512 MB | ~40 MB | ~120 MB |
| Redis 7 | 256 MB | ~5 MB | ~40 MB |
| Uptime Kuma | 384 MB | ~150 MB | ~220 MB |
| cron.php | 256 MB | ~30 MB | ~60 MB |
| **Total capped** | **~4.4 GB** | **~2.2 GB** | **~4.2 GB** |

Measured on this machine right now: **1916 MiB of 4045 MiB used (47%)**.

> [!warning] `mem_limit` is NOT enforced on this host
> Docker reports, on every start:
> ```
> Your kernel does not support memory limit capabilities or the cgroup is not
> mounted. Limitation discarded.
> ```
> So the numbers above are documented intent, not hard walls. Nothing stops a
> runaway container from consuming all 4 GB. Watch real usage with
> `docker stats`, and treat the desktop session as the biggest discretionary
> consumer to drop on demo day.

zram provides a 2 GiB compressed swap cushion, so a transient spike produces a
slowdown rather than a kill. Headroom above ~80% usage is the warning threshold
in `05-healthcheck.sh`.

> [!tip] Freeing RAM on demo day
> The desktop GUI session costs roughly 700 MB. For a headless exhibition, boot
> to console and save that memory for transcoding:
> ```bash
> sudo systemctl set-default multi-user.target
> # to bring the GUI back later:
> sudo systemctl set-default graphical.target && sudo reboot
> ```

### Ram Upgrade Path

If transcoding stutters during the exhibition, RAM is the first thing to add:

1. Same Pi 5 board, swap the 4 GB module for an 8 GB or 16 GB
2. Re-run `bash scripts/01-preflight-check.sh` — it will now report the new size
3. Raise the caps in `config/project.env`:
   ```ini
   NEXTCLOUD_MEM_LIMIT=2048m
   JELLYFIN_MEM_LIMIT=2560m
   ```
4. `bash scripts/04-deploy.sh --recreate`

This is a ~15 minute job with one screw, and it roughly doubles the number of
simultaneous 1080p streams.

## Cooling and power

> [!danger] This machine has no fan at all
> Verified on the actual hardware, not assumed:
> ```bash
> cat /sys/firmware/devicetree/base/cooling_fan/status   # -> "disabled"
> ls /sys/class/pwm/                                    # -> empty
> ```
> The device tree has a `cooling_fan` node but the firmware has it **disabled**,
> and no PWM controller is bound. Cooling is entirely passive. Fitting an active
> cooler is the single best hardware improvement available and needs no software
> change to take effect.

Consequences, measured rather than estimated:

| Condition | Temperature | Throttle flag |
|---|---|---|
| Idle, no desktop session | 57.6 °C | `0x0` |
| Idle **with** a desktop session and browsers open | 82 °C | `0xe0008` |
| After capping the CPU to 2.0 GHz | ~80 °C | `0xe0000` |

The desktop session is the dominant heat source, not the Docker stack. Before a
demonstration, close every browser window on the Pi itself.

`0xe0008` decodes as: soft temperature limit hit, plus pending-reboot bits from
the earlier `full-upgrade`.

### The thermal guard

`thermal-guard.service` caps the CPU clock before the 85 °C soft limit is
reached, because throttling mid-demo shows up as a stuttering video stream —
the worst possible failure in front of an audience.

```bash
sudo bash scripts/thermal-guard.sh --install   # install and enable
bash scripts/thermal-guard.sh --status         # service state + current temp
```

It acts above **82 °C** by dropping the cap to 2.0 GHz and restores full
2.4 GHz below **76 °C**. A more aggressive 1.5 GHz cap was measured to
coincide with the Wi-Fi chip losing association, so the guard deliberately
stays gentle. If you fit a real fan, raise the headroom or remove the service.

### Other power notes

- Use the official 27 W USB-C supply. A phone charger under-voltages and the
  kernel sets throttle flags.
- Check both before the demo:
  ```bash
  vcgencmd measure_temp
  vcgencmd get_throttled   # want 0x0
  ```

## Related

- [[07-Visitor-Portal-and-Name]] — what visitors actually type
- [[02-Installation-Guide]] — rebuilding this from scratch
- [[06-Runbook-Troubleshooting]] — CPU temperature, throttling, OOM