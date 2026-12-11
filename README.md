# NexVault — Your cloud. Your control.

### Annual Day 2026 · Self-hosted family private cloud

Raspberry Pi 5 + Docker + Nextcloud + Jellyfin, serving a live visitor
demonstration over the venue Wi-Fi.

**What a visitor does:** joins the Wi-Fi already in the room, opens
`http://192.168.42.1` (no port) in a browser, taps **Get my account**, then
Files / Films / Status. The IP is printed on the page; `annualday.local` also
works on Android and laptops. The page footer shows live free space on the Pi.

Full operating manual: open [`vault/Home.md`](vault/Home.md) in Obsidian.

---

## Quick start (from a blank SD card)

```bash
sudo bash scripts/00-bootstrap-root.sh     # the only step needing a password
newgrp docker

bash scripts/01-preflight-check.sh         # read-only audit of the hardware
bash scripts/02-setup-storage.sh           # data tree + generated secrets
sudo bash scripts/03-wifi-hotspot.sh       # verify Wi-Fi, print the demo card

bash scripts/04-deploy.sh                  # start the stack (7 containers)
bash scripts/10-jellyfin-setup.sh          # unattended Jellyfin first run
bash scripts/11-demo-library.sh            # demo films/series/music + Nextcloud photos
bash scripts/12-uptime-kuma-setup.sh       # public status page + monitors (NOT the wizard)
bash scripts/09-portal.sh                  # render the page, QR codes, start it

sudo bash scripts/06-security-hardening.sh # lock-down; encryption ON (master key)
bash scripts/17-privacy-hardening.sh      # firewall, isolation, privacy, brute-force limits
sudo bash scripts/thermal-guard.sh --install
bash scripts/07-demo-mode.sh               # demo accounts + warm caches

bash scripts/05-healthcheck.sh             # must print READY FOR DEMO
```

Each script is idempotent — re-running it is the intended way to fix things.

---

## Daily use

```bash
bash scripts/05-healthcheck.sh     # is it ready to demo?
bash scripts/07-demo-mode.sh       # prep + print the visitor card
bash scripts/09-portal.sh --check  # is the landing page and name working?
bash scripts/09-portal.sh --render # regenerate the page after a network change
sudo bash scripts/backup.sh --install   # one time: nightly 02:30 backup timer
bash scripts/backup.sh --status         # scheduled? how old is the newest backup?
sudo bash scripts/backup.sh             # snapshot right now (verify with --verify)
sudo bash scripts/restore.sh --list     # what backups are on the drive?
sudo bash scripts/restore.sh --dry-run  # show the restore plan without touching data
```

---

## Layout

```
config/project.env      ports, paths, pinned image tags   (committed)
config/secrets.env      generated passwords, mode 600     (never committed)
docker/                 compose files
portal/                 visitor page: *.in templates + generated output + QR codes
scripts/                00 … 12, plus thermal-guard
vault/                  the Obsidian documentation vault
```

Anything under `portal/` that is *not* `.in` is **generated** — edit the
template, then re-run `scripts/09-portal.sh`.

---

## Ground rules learned the hard way

* **`wlan0` hosts the visitor access point (`AnnualDay-Cloud`); `eth0` carries
  the internet.** The AP subnet (`192.168.42.0/24`) is closed by design — manual
  IP, no default route, DHCP-only dnsmasq, and a FORWARD reject rule. Don't put
  `wlan0` back into client mode: that takes the visitor network down. `eth0` is
  how the box is managed. See `vault/02-Installation-Guide` §3.
* **Never run a command that takes an interface down.** Use the read-only
  `--status` modes.
* **This Pi has no fan.** `cooling_fan` is `disabled` in the device tree and
  `/sys/class/pwm` is empty. `thermal-guard.service` caps the CPU before the
  85 °C throttle point.
* **Jellyfin is pinned to 12.1.** 10.10.7 cannot complete its first-run wizard
  over the API. Jellyfin 12 requires the `Authorization:` header, not
  `X-Emby-Authorization:`. It also refuses to index still images, so there is no
  Photos library — photos live in Nextcloud.
* **`mem_limit` is not enforced on this kernel.** The values in `project.env`
  are a documented budget, not walls. Watch `docker stats`.
* **`apt` needs `-o Acquire::ForceIPv4=true`.** IPv6 DNS resolves on this box
  but there is no IPv6 route, so IPv6-first fetches fail with a misleading
  "Temporary failure resolving" message.