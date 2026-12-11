# NexVault — Visitor Portal, IP and the `.local` Name

> [!abstract] What a visitor does
> 1. Joins the Pi's own Wi-Fi: **`AnnualDay-Cloud`** (password `20262026`) —
>    no router, no external internet needed. Or scans `portal/qr/wifi.png`.
> 2. Types **`http://192.168.42.1`** in a browser (no port). `annualday.local`
>    also works on Android and laptops; iOS does not resolve `.local`.
> 3. Taps **Get my account** — a unique guest name and 4-digit PIN appear.
>    **Open my files** signs in automatically; the Nextcloud tile asks for the
>    ID and PIN. No two visitors share an account.
>
> The portal prints the IP it is reachable at and a live free-storage line in
> the footer. The Wi-Fi is local-only; "no internet" is expected.

---

## Why the IP is primary

An IP in a printed card used to be a support problem: DHCP can move it and a
typo is a dead end. On this box the visitor address is **static**: the AP
profile owns `192.168.42.1`, so it does not move after a reboot. A numeric IP is
also the only address that works on every phone:

- iOS/iPadOS deliberately does not resolve `.local` names typed into Safari.
- Android's Private DNS and "no internet" handling can bypass local DNS when
  mobile data is on.
- A phone joining a closed AP may keep mobile data as its default route; a
  numeric address still reaches the Pi on the Wi-Fi subnet.

`annualday.local` remains as a friendly name for Android and laptops. It is a
bonus, not the instruction. The page, the portal QR and the printed card all
encode `http://192.168.42.1/`.

The renderer bakes whichever address is live when the page is built — the
visitor-AP address (`192.168.42.1`) normally, the wired address
(`192.168.110.75`) if the AP is down. It never hard-codes `.local` into a QR.

| | Android | Windows / Linux / macOS | iPhone / iPad |
|---|---|---|---|
| `192.168.42.1` resolves? | **yes** | **yes** | **yes** |
| `annualday.local` resolves? | **yes** | **yes** | **no** |
| Use on this demo | IP or name | IP or name | the IP |

---

## The Pi hosts its own Wi-Fi: `AnnualDay-Cloud`

Since the exhibition brief became "the box must work with **no router and no
external internet**", `wlan0` runs a private access point:

| | |
|---|---|
| SSID | `AnnualDay-Cloud` |
| Password | `20262026` |
| Subnet | `192.168.42.0/24` — the Pi is `192.168.42.1` |
| Leases | `192.168.42.10 – 192.168.42.120`, handed out by dnsmasq |

The AP is **closed by design**: no NAT, no default route on `wlan0`, a FORWARD
reject rule for the subnet, and dnsmasq strictly DHCP-only. Visitors reach the
Pi's services but nothing on the internet. `eth0` keeps the box itself online
and reachable for administration (`192.168.110.75`).

So "what a visitor does" becomes:

1. Join **`AnnualDay-Cloud`** (password `20262026`) — no router required, or
   scan the join QR on the card / portal (`portal/qr/wifi.png`).
2. Open **`http://192.168.42.1`** (no port), or scan the portal QR. The
   friendly name `annualday.local` is optional.
3. Tap **Get my account** and keep the name + 4-digit PIN it shows. **Open my
   files** signs in automatically; the Nextcloud tile asks for the ID and PIN.
   The account works in both Nextcloud and Jellyfin, and the private folder in
   Files belongs only to that visitor.

See [[02-Installation-Guide#3. Visitor Wi-Fi]] for the profile, dnsmasq and
firewall details; `scripts/03-wifi-hotspot.sh` owns the lifecycle (`--status`,
`--ap`, `--teardown`).

## Installing it like an app

The welcome page includes a web-app manifest and app icons
(`portal/qr/manifest.webmanifest`, `portal/qr/icon-{192,512}.png`,
`portal/qr/apple-touch-icon.png`), so visitors can *install* the portal instead
of keeping it in a browser tab — a quiet win at a demo table, where people
reach for their home screen first:

- **Android / Chrome:** *Settings menu → Add to Home screen / Install app*.
- **iPhone / iPad:** Share → *Add to Home Screen*. The `apple-touch-icon.png`
  gives it a tidy rounded-square icon instead of a screenshot thumbnail.
- **Desktop Chrome/Edge:** the install button in the address bar.

The manifest and icons are regenerated on every page render and need no compose
change: they live next to the QR codes, in the one static directory the nginx
container has bound.

---

## Getting back to the portal from inside an app

A visitor who taps "Nextcloud", wanders into the Files app, and wants to try
Jellyfin should not have to re-type the name. So the `portal` nginx container
does not just serve the landing page — it is also the **reverse proxy for all
three apps**, and it injects a small "back to the portal" badge into every page:

- **Appearance:** a fixed badge in the **bottom-left** corner (bottom-right, or
  the top, collides with the apps' own chrome).
- **Link target:** `http://$host/`, so it returns to the portal whether the
  visitor arrived by name (`annualday.local`) or by IP (`192.168.42.1`).
- **CSS-only, no JavaScript.** Nextcloud sends a nonce-based CSP for scripts
  (`script-src 'nonce-…' 'strict-dynamic'`), so any injected `<script>` is
  blocked; but `style-src` allows `'unsafe-inline'`, so a plain `<a>` plus a
  `<style>` block works everywhere. An injected script would silently do nothing.
- **Injection point:** `sub_filter '</body>' …`. Upstreams are asked for
  `Accept-Encoding: ""` so nginx sees uncompressed HTML; nginx then gzips the
  filtered response itself.

This is why ports `8080`, `8096` and `3001` are published by the `portal`
container rather than by the apps' own containers — one nginx owns the URLs and
the badge. Verify it is present (use an app page that renders, not a redirecting
root):

```bash
for u in "8080 /login" "8096 /web/" "3001 /dashboard"; do
  set -- $u
  printf '  :%s%-11s -> ' "$1" "$2"
  curl -s "http://127.0.0.1:$1$2" | grep -q 'class="ad-back"' \
    && echo "badge present" || echo "NO BADGE"
done
# and confirm it survives gzip, which is how a real browser asks:
curl -s --compressed http://127.0.0.1:8096/web/ | grep -q 'class="ad-back"' \
  && echo "badge present under gzip"
```

> [!note] Why the check uses `/login`, `/web/` and `/dashboard`
> Hitting `/` on these apps does not work: Nextcloud redirects to `/login`, and
> Uptime Kuma returns a 302 from `/`. A redirect body has no `</body>`, so
> `sub_filter` has nothing to inject into. Check a real page.

The two nginx traps behind this (the `proxy_set_header` inheritance rule and the
`sub_filter`/gzip interaction) are written up in
[[06-Runbook-Troubleshooting#The reverse-proxy gateway]].

---

## Why there is no "Sign in" sheet

When a phone joins a Wi-Fi network it sends a probe to check whether the network
has internet:

| Device | Probe |
|---|---|
| Android / Chrome | `GET http://connectivitycheck.gstatic.com/generate_204` |
| iOS / Safari | `GET http://captive.apple.com/hotspot-detect.html` |
| Windows | `GET http://www.msftconnecttest.com/connecttest.txt` |
| Firefox | `GET http://canonical.host/canonical.html` |

If the answer is not what the OS expects, the phone assumes it is on a captive
portal and opens a full-screen **"Sign in to network"** sheet. That sheet is
owned by the phone, not by this page; it slows the demo and can steal the
browser away from the address the visitor was told to type.

NexVault deliberately answers the probes with the **"network is fine"**
response instead:

- Android: `204 No Content`
- Apple: the `Success` page
- Windows / Firefox: the expected connect-test body

`portal/nginx.conf.in` owns those handlers. This is what keeps Wi-Fi as the
phone's default route even when mobile data is on, so a typed IP reaches the Pi
instead of leaking to the carrier. It also means **no phone-owned sign-in sheet
appears**. The visitor opens Safari/Chrome and types the address printed on the
page.

The AP is still closed on purpose: no route, no NAT, no upstream DNS, and a
FORWARD reject for `192.168.42.0/24`. Validating the probe does not provide
internet; it only tells the phone "this Wi-Fi is usable", which is exactly what
we want for a local-only demo.

Verify both answers before doors open:

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.42.1/generate_204
# 204
curl -s http://192.168.42.1/hotspot-detect.html | grep -q Success && echo ok
# ok
```

`scripts/05-healthcheck.sh` checks the same two paths. The old "captive popup"
idea (a redirect from the probe) is deliberately **not** used: it would show the
phone's own sheet rather than this page.

## Keeping the name honest

The single most important detail in `portal/avahi-daemon.conf`:

```ini
allow-interfaces=wlan0,eth0,lo
deny-interfaces=docker0,br-*
```

***Adaptive on purpose.*** Avahi publishes an address record for **every
interface** it sees. The box deliberately advertises on `wlan0` **and** `eth0`,
so `annualday.local` resolves on whichever network it is connected to — the
visitor AP (`192.168.42.1`), or the wired LAN when the AP is down. Docker
bridges
(`docker0`, `br-*`) are still excluded, because `annualday.local` resolving to
`172.18.0.1` is a name that "works" and then shows nothing. Verify with:

```bash
avahi-resolve -4 -n annualday.local
# annualday.local    192.168.42.2      (Nextcloud alias, live on wlan0)
# annualday.local    192.168.110.75    (AP down, wired link up)
```

`scripts/05-healthcheck.sh` does exactly this and warns if the name points at an
address that is not live on this box — i.e. neither the Wi-Fi nor the wired
address.

---

## Rebuilding the page

The page is generated, never hand-edited. Edit `portal/index.html.in` (template)
or `portal/nginx.conf.in`, then:

```bash
bash scripts/09-portal.sh --render   # substitute values, regenerate QR codes
bash scripts/09-portal.sh            # render, deploy, verify
bash scripts/09-portal.sh --check    # verify only
```

The renderer substitutes `@WIFI_IP@` (the address of whichever network is live
— Wi-Fi first, wired as the fallback), `@HOSTNAME@`, the ports and image tags
from `config/project.env`, and probes each service so the page shows a true
up/down state. Each app tile carries a small status pill (green *online* /
orange *down*) measured **at render time**, and a hero banner above the tiles
collapses the three pills into one "all systems go / some services are down"
statement. The footer stamps when the page was rendered — re-run `--render`
after any service change to refresh them. The Wi-Fi PSK is read live from
NetworkManager and injected into the page and the join QR; no demo password is
injected. A print stylesheet makes the page legible if a volunteer prints it as
instructions.

QR codes, the app icons and the PWA manifest all live in `portal/qr/` and are
regenerated whenever the page is rendered
(`scripts/gen-portal-icons.py`, which needs Python `Pillow`).

---

## Printing the card

```bash
bash scripts/09-portal.sh --qr
```

prints the visitor card and refreshes the PNGs. Print on A6 stock and leave a
pen by it. The card deliberately shows **both** the name and the IP, plus the
Wi-Fi join QR.

> [!tip] For the exhibition desk
> Print one A5 sheet per app with the corresponding QR code
> (`portal/qr/wifi.png` to join, then `nextcloud.png`, `jellyfin.png`,
> `kuma.png`). Visitors point their own phone at it and never type anything.
> The page itself also shows the join QR under **Scan to join**.

---

## Related

* [[02-Installation-Guide#3. Visitor Wi-Fi]] — the visitor AP setup in detail
* [[01-Architecture-and-Hardware]] — the mDNS and portal services in the diagram
* [[06-Runbook-Troubleshooting]] — the name does not resolve
* [[04-Mobile-Demo-Guide]] — what to say when someone cannot get in