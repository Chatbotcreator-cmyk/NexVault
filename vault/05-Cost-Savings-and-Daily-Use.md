---
title: Cost Savings and Daily Use
tags: [cost, daily-use, economics]
date: 2026-10-01
---

# Everyday Usability & Cost-Savings Analysis

> [!warning] Prices are indicative
> Cloud and hardware prices move constantly and I cannot verify them from this
> machine. Every figure below is a rounded, clearly-labelled estimate. **Check
> the current price on the morning of the exhibition** and update this table —
> an examiner will look.

## Hardware cost — paid once

| Item | Spec | Approx. cost |
|---|---|---|
| Raspberry Pi 5, 4 GB | This machine. 8 GB version adds ~20% | $50–60 |
| Official 27 W PSU | Under-volted chargers cause throttling | $12 |
| Active cooler | Passive alone hits 80 °C under a transcode | $5 |
| Case | Any; add a fan if you skip the cooler | $8 |
| 32 GB microSD (root) | Already in this machine | $8 |
| 64 GB USB 3.0 pendrive | The data volume — add later | $10 |
| Ethernet cable + HDMI | Usually have them | $5 |
| **Total** | | **~$98–108** |

Annual running cost: **electricity only**, about 5 W idle / 12 W under load,
roughly **$2–3 a year**. There is no subscription because there is no vendor.

## The services being replaced

| Would otherwise pay for | Typical cost | What this project gives |
|---|---|---|
| Cloud photo/document storage | $10–12 / month for 200 GB–1 TB | Unlimited local storage, plus the USB drive |
| Streaming service | $12–16 / month | Local library on Jellyfin |
| Off-site backup | $6–8 / month | Backups to your own second drive |
| **Combined** | **~$28–36 / month ≈ $340–430 / year** | **$0 / month** |

### Payback

| Comparison | Annual saving | Payback on ~$100 hardware |
|---|---|---|
| Storage alone ($100/yr) | $100 | ~12 months |
| Storage + streaming ($340/yr) | $340 | **~3.5 months** |
| Full stack ($430/yr) | $430 | ~2.8 months |

Over four years that is roughly **$1,600 of subscriptions versus $100 of
hardware** — and the hardware is still there at the end.

> [!tip] The argument that actually lands with parents
> It is not the money. It is: *"my children's photos are not sitting on someone
> else's computer. If the account is banned, expired, or the company folds, the
> photos are still on a disk in our house. Nobody can take them away, and nobody
> is looking at them."*

## What is deliberately **not** claimed

Say these if someone pushes, because a wrong claim costs you the whole talk:

- **Not free.** Power, the drive, and your time. Someone must update it.
- **Not as convenient.** No global CDN, no offline access on a plane, no
  4 TB of space for the price of a coffee.
- **Not available when you are away** unless you set up VPN access. Out of the
  box, the cloud is only reachable from your own network.
- **Not a backup on its own.** One disk is one failure away from gone. See
  [[03-Security-and-Encryption#Backups]] — this is the real weakness and the
  honest answer to "what happens if the drive dies?"
- **Requires someone technical.** Not a gift for a non-technical relative. The
  scripts exist so that person is you.

## Day-to-day use

### For the family

**Photos and documents → Nextcloud.** Install the app (iOS / Android), log in
with the personal account, turn on *Auto-upload*. The camera roll syncs in the
background and is on the drive within a minute.

| Task | Where | Note |
|---|---|---|
| See my photos on my laptop | Nextcloud desktop client | Set to start on login |
| Share a folder with a relative | Nextcloud → share → user | Better than a link; revocable |
| Share a link with anyone | Nextcloud → share → link | Expires in 1 day, password set |
| Encrypt a drive/hand-over | Nextcloud WebDAV or the desktop client | File stays encrypted everywhere |

**Films and music → Jellyfin.** Point it at `/srv/annualday/media` once. The
Jellyfin app on any TV, phone, or tablet signs in with the same account.

| Task | Where |
|---|---|
| Add a film | Copy the file into `media/films`, then Dashboard → Scan Library |
| Watch on a phone | Jellyfin app → sign in → play |
| Watch on the TV | Jellyfin → Cast / DLNA to the TV |

### For you, the maintainer

| Frequency | Task | Command |
|---|---|---|
| Weekly | Health check | `bash scripts/05-healthcheck.sh` |
| Monthly | Updates | `sudo apt update && sudo apt full-upgrade`, then `bash scripts/04-deploy.sh` to pick up new images |
| Monthly | Prune old images | `docker image prune -af` and `docker system df` |
| Nightly | Backup | cron entry from [[03-Security-and-Encryption#Backups]] |
| Before any demo | Warm caches, check accounts | `bash scripts/07-demo-mode.sh` |
| Before any demo | Check the landing page and name | `bash scripts/09-portal.sh --check` |
| When the network changes | Re-render the page + QR codes | `bash scripts/09-portal.sh --render` |
| Yearly | Replace / re-image the drive | `scripts/08-prepare-pendrive.sh` |

> [!tip] The page is generated, so a Wi-Fi change is not a big deal
> If the Pi gets a new address, `bash scripts/09-portal.sh` re-renders the page,
> the QR codes and the printed card from the new values. The **name**
> `annualday.local` does not change either way, so visitors who already
> bookmarked it are unaffected.

```bash
# The one command that answers "is it healthy?"
bash ~/annualday-cloud/scripts/05-healthcheck.sh
```

### Routine maintenance, honestly

Updates are the part people skip and then discover at the worst moment. The
service that will quietly stop working after a year is the one nobody opened
since the exhibition: a certificate expiring, an image with a CVE, a database
needing a migration. Put the monthly check in a phone reminder. That is the
whole difference between a demo that works and a cupboard that rots.

## A five-year view

| Year | What happens |
|---|---|
| 1 | Builds, demos, works. Hardware ~$100 |
| 2 | Two update sessions. One "why is the cloud down" call |
| 3 | USB drive replaced (~$10). Nothing else |
| 4 | 4 GB is genuinely tight if the family grew — this is when the RAM upgrade pays |
| 5 | Still running. A Raspberry Pi 6 exists, so migrate with the same scripts |

The scripts are written to be re-runnable on new hardware: change
`DATA_ROOT`, run `00` → `02` → `04`, and the stack comes back.

## Talking points that work

- *"The monthly bill goes to zero. The electricity bill goes up by about one
  unit a month."*
- *"Every photo in this house is on a disk in this house."*
- *"Three hundred people will walk past this table today. Not one of them will
  see an advertisement, because there is no company to advertise."*
- *"If I pull the plug, the internet doesn't notice. Nothing about this depends
  on someone else's computer staying switched on."*

## Related

- [[04-Mobile-Demo-Guide]] — the live script
- [[01-Architecture-and-Hardware]] — what limits this design
- [[03-Security-and-Encryption]] — the honest weaknesses