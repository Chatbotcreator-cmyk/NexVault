---
title: Mobile Demo Guide
tags: [demo, exhibition, visitors]
date: 2026-10-05
---

# Interactive Mobile Demo Guide

For parents and visitors at the exhibition. They bring their **own phone**, join
the **Pi's own Wi-Fi** (`AnnualDay-Cloud`), and see their **own screen** light
up with their own files. That is what makes it convincing — no router, no
provider, no internet needed.

> [!abstract] The one thing a visitor needs to know
> **Type `annualday.local` in a browser.**
> On an iPhone use `http://192.168.42.1:8088` instead — iOS will not resolve
> `.local` names. Full explanation in [[07-Visitor-Portal-and-Name]].

## The 3-minute story

| Time | What you do | What the visitor sees |
|---|---|---|
| 0:00 | Hand them the printed card | `annualday.local` in large type, plus an IP |
| 0:20 | They join the Wi-Fi | `AnnualDay-Cloud` — the AP hosted right on the Pi |
| 0:40 | They open the name | A welcome page: Files / Films / Status |
| 1:00 | They sign in | Their own account on the Pi |
| 1:20 | Upload a photo from their phone | It appears in the cloud within seconds |
| 1:50 | Open Jellyfin, play a film | It streams from the Pi, in the hall |
| 2:30 | Log out, delete the file | The data is gone. It really was local |

## Before doors open

```bash
bash scripts/05-healthcheck.sh     # must print READY FOR DEMO
bash scripts/07-demo-mode.sh       # accounts, cache warm-up, prints the card
bash scripts/09-portal.sh --check  # the landing page and the name
bash scripts/10-jellyfin-setup.sh --check
```

Physical checklist:

- [ ] Pi on the **27 W official PSU**, mains not a laptop USB port
- [ ] `vcgencmd get_throttled` returns `0x0`
- [ ] Temperature under 82 °C: `vcgencmd measure_temp`
      > [!warning] This Pi has **no fan**
      > `/sys/firmware/devicetree/base/cooling_fan/status` is `disabled`.
      > Cooling is passive, so before doors open close the **whole desktop
      > session**. Measured: with a terminal emulator and the `labwc` compositor
      > redrawing a screen the chip sits at 84–85 °C, while `docker stats` shows
      > every container near 0% CPU — the desktop, not the showcase, is the heat
      > source. `thermal-guard.service` caps the CPU at 2.0 GHz automatically.
- [ ] USB drive mounted at `/srv/annualday` (`df -h /srv/annualday`)
- [ ] `avahi-resolve -4 -n annualday.local` returns the **visitor AP** address
      (`192.168.42.1`)
- [ ] **Tested on a real Android phone *and* a real iPhone**
- [ ] One laptop on `eth0` as a fallback
- [ ] Screen brightness up; a cheap HDMI monitor shows `vcgencmd measure_temp`

## The visitor card

```bash
bash scripts/09-portal.sh --qr
```

Print on A6 stock and leave a pen by it. The card shows **both** the name and
the IP, because a card with only one of them is a card that fails for half the
room.

```
1. Join Wi-Fi     : AnnualDay-Cloud  (password 20262026)
   Join QR        : portal/qr/wifi.png
2. Open           : http://annualday.local
   iPhone/iPad?   : http://192.168.42.1:8088
3. Tap            : "Get my account"
   You get        : a unique guest name + 4-digit PIN, shown once.
```

Every visitor gets a **different** login. The account is created on demand by
`ad_provisioner`, so there is no shared demo password and no way for one
visitor to open another visitor's files. The same name + PIN opens both
Nextcloud (Files) and Jellyfin (Films).

> [!tip] Cheaper than a card
> Print one A5 sheet per app with its QR code — `portal/qr/wifi.png` (join the
> Wi-Fi), `nextcloud.png`, `jellyfin.png`, `kuma.png`. Visitors point their own
> phone at it and type nothing at all. The QR codes deliberately encode the
> **IP**, because a QR pointing at `.local` silently fails on every iPhone.

## What to say, in the visitor's words

> "Join the Wi-Fi **`AnnualDay-Cloud`** — password on the card.
> Now open **`annualday.local`** in your browser.
> Everything you see is running on this little computer right here.
> Nothing you upload goes to a company in another country."

Then let them drive. Do not take their phone.

## Handling the phone-shaped problems

| Symptom | Cause | Fix |
|---|---|---|
| Name does not open | iOS and `.local` | Use the IP: `http://192.168.42.1:8088` |
| "Safari cannot open the page" on iOS | as above, plus captive-portal interference | Turn off **Private Relay** and VPN, then retry |
| Nothing loads at all | Phone is on mobile data, not the demo Wi-Fi | Look for the Wi-Fi icon, turn off cellular data |
| Nextcloud shows "untrusted domain" | Host header not in `trusted_domains` | `bash scripts/09-portal.sh --prepare` |
| Page loads but no thumbnails | Cold cache on a slow SD card | Wait 5 s; it warms after the first visitors |
| Film buffers | Thermal throttling | Check `vcgencmd measure_temp`; expect 5 s to settle |
| `annualday.local` resolves to `172.18.x` | Avahi advertising a Docker bridge | See [[07-Visitor-Portal-and-Name#Keeping the name honest]] |

## Resetting between visitors

```bash
bash scripts/07-demo-mode.sh --reset
```

Wipes every visitor account (Nextcloud + Jellyfin) and the local account
registry. Run it every morning and again at the end of the day. The next
visitor who taps "Get my account" starts from a clean slate.

To inspect or purge accounts by hand:

```bash
bash scripts/16-guest-accounts.sh --list
bash scripts/16-guest-accounts.sh --purge      # asks for confirmation
```

## If the demo goes wrong

1. **Never restart the Pi in front of the audience.** A reboot is visible and
   reads as broken.
2. Check `scripts/05-healthcheck.sh` output — it names the failing component.
3. Fall back to the QR card on your phone showing a direct service address.
4. Worst case, show the Nextcloud UI on the projector. It proves the point just
   as well and needs no visitor phone.

## The two-minute technical deep-dive

For the visitor who asks "is this really yours?"

> "Yes. It's a Raspberry Pi 5 — the size of a credit card — running Nextcloud,
> Jellyfin, PostgreSQL and Redis in Docker. The files are on a USB drive in
> this box. There is no cloud provider involved, and no subscription.
> If I pull the USB drive out, everything disappears."

Then optionally:

```bash
vcgencmd measure_temp              # it is a real computer, it runs hot
docker ps --format '{{.Names}}'    # the whole stack, running here
avahi-resolve -4 -n annualday.local
```

## Related

* [[07-Visitor-Portal-and-Name]] — the portal page, the name, the QR codes
* [[02-Installation-Guide#3. Visitor Wi-Fi]] — the visitor AP setup in detail
* [[01-Architecture-and-Hardware]] — services, ports, cooling reality
* [[06-Runbook-Troubleshooting]] — deeper recovery steps