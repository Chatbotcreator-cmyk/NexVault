#!/usr/bin/env bash
# ==============================================================================
#  03-wifi-hotspot.sh  --  NexVault
#
#  Visitor connectivity for THIS machine.
#
#  DESIGN (current):
#    * eth0 carries the internet and the admin session (192.168.110.x).
#    * wlan0 HOSTS the visitor network as a standalone AP:
#
#          visitor phone --joins--> "AnnualDay-Cloud" (this Pi's own Wi-Fi)
#          visitor phone --browser--> http://192.168.42.1      (portal)
#                                    http://192.168.42.1:8080   (Nextcloud)
#                                    http://192.168.42.1:8096   (Jellyfin)
#
#    * The AP subnet (192.168.42.x) is CLOSED by design: phones get a DHCP
#      lease from the Pi's dnsmasq, but nothing is NATed or forwarded to the
#      internet (a FORWARD rule rejects the subnet) and the AP has no default
#      route. Visitors reach the Pi's services and nothing else - the "no
#      internet sharing" requirement from the Annual Day brief.
#
#  The two companion pieces that make this closed network work:
#    * /etc/dnsmasq.d/annualday-ap.conf  -> DHCP leases 192.168.42.10-120
#    * annualday-ap-fw.service (iptables)-> FORWARD reject from/to the AP subnet
#
#  Modes:
#    (default / --lan)   Verify the services are reachable and print the
#                        visitor card. Non-destructive.
#    --ap                Make sure the standalone AP profile exists and is up
#                        (SSID/password below; closed network, no NAT).
#    --teardown          Delete the AP profile (wlan0 then goes back to
#                        NetworkManager autoconnect - e.g. the "billabong"
#                        client profile if one is still defined).
#    --status            Show current connectivity + which services answer.
#
#  Usage:
#    bash scripts/03-wifi-hotspot.sh              # verify + visitor card (safe)
#    bash scripts/03-wifi-hotspot.sh --status     # connectivity report
#    sudo bash scripts/03-wifi-hotspot.sh --ap    # ensure the AP is up
#    sudo bash scripts/03-wifi-hotspot.sh --teardown
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"

MODE=lan
case "${1:-}" in
  --lan|--lan-mode) MODE=lan ;;
  --ap|--hotspot)   MODE=ap ;;
  --teardown)       MODE=down ;;
  --status)         MODE=status ;;
  -h|--help)        sed -n '2,30p' "$0"; exit 0 ;;
esac

# Hotspot settings (used by --ap / --status). Closed AP: manual IP on
# 192.168.42.x, never a default route; dnsmasq serves DHCP on that subnet
# and the firewall rejects forwarding (no internet sharing).
AP_IP=192.168.42.1
# A second address on the same AP. The portal's top Nextcloud tile uses it so
# the browser gives Nextcloud its own cookie jar and the tile always asks for a
# login, while "Open my files" auto-signs in on the main address.
NC_LOGIN_IP=192.168.42.2
AP_CIDR=24
CONN="annualday-ap"
AP_SSID="${HOTSPOT_SSID}"
AP_PASS="${HOTSPOT_PASSWORD:-20262026}"   # printed on the visitor card

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; N=""; fi
step() { echo; echo "${B}== $*${N}"; }
ok()   { echo "${G}   [ok]${N} $*"; }
warn() { echo "${Y}   [warn]${N} $*"; }
die()  { echo "${R}   [FAIL]${N} $*" >&2; exit 1; }

# The Wi-Fi (wlan0) address is what visitors use to reach the Pi.
wifi_ip() { ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1; }
# The friendly name published over mDNS by avahi-daemon. This is what visitors
# should actually type - an IP in a printed card is a support question waiting
# to happen. See portal/avahi-daemon.conf.
friendly_name() {
  local h; h="$(hostname -s 2>/dev/null)"
  printf '%s.local' "${h:-annualday}"
}
MHOST="$(friendly_name)"
wifi_ssid() { nmcli -t -f 802-11-wireless.ssid con show "$1" 2>/dev/null | cut -d: -f2-; }
active_wifi_con() { nmcli -t -f DEVICE,CONNECTION device 2>/dev/null | awk -F: '$1=="wlan0"{print $2}'; }

# ================================================================== STATUS ===
if [[ "$MODE" == status ]]; then
  step "Current connectivity"
  echo "       wlan0 SSID   : $(wifi_ssid "$(active_wifi_con)")"
  echo "       wlan0 IP     : $(wifi_ip)"
  echo "       default route: $(ip route show default | awk '/default/{print $3" via "$5}')"
  echo "       internet     : $(curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://github.com 2>/dev/null) (github.com)"
  echo
  step "Is the AP profile present?"
  if nmcli -t -f NAME con show 2>/dev/null | grep -qx "$CONN"; then
    if nmcli -t -f DEVICE,CONNECTION device 2>/dev/null | grep -q "^wlan0:$CONN"; then
      echo "       $CONN exists and is ACTIVE - visitors join '$(wifi_ssid "$CONN")'"
    else
      echo "       $CONN exists but is not active (start it with --ap)"
    fi
  else
    echo "       no '$CONN' profile yet (create it with --ap)"
  fi
  echo
  step "Services reachable on the Wi-Fi IP"
  WIP="$(wifi_ip)"
  if [[ -n "$WIP" ]]; then
    for entry in "nextcloud $NEXTCLOUD_PORT /status.php" "jellyfin $JELLYFIN_PORT /health" "uptime-kuma $KUMA_PORT /"; do
      set -- $entry
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$WIP:$2$3" 2>/dev/null)
      printf '       %-12s http://%s:%-5s -> %s\n' "$1" "$WIP" "$2" "$code"
    done
  else
    warn "wlan0 has no IPv4 address - is it connected to Wi-Fi?"
  fi
  exit 0
fi

# ================================================================ TEARDOWN ===
if [[ "$MODE" == down ]]; then
  step "Removing the optional AP profile"
  [[ $EUID -eq 0 ]] || die "Needs root to modify connections. Use: sudo bash $0 --teardown"
  if nmcli -t -f NAME con show 2>/dev/null | grep -qx "$CONN"; then
    nmcli connection delete "$CONN" && ok "'$CONN' deleted (wlan0 free to autoconnect again; eth0 keeps the internet)"
  else
    ok "no '$CONN' profile to delete"
  fi
  exit 0
fi

# ===================================================================== AP ===
if [[ "$MODE" == ap ]]; then
  [[ $EUID -eq 0 ]] || die "Needs root. Use: sudo bash $0 --ap"
  command -v nmcli >/dev/null || die "NetworkManager (nmcli) not found"
  step "Standalone AP mode (closed network, no internet sharing)"
  UPLINK="$(ip route show default | awk '/default/{print $5}' | head -1)"
  echo "       current wlan0 network: $(wifi_ssid "$(active_wifi_con)")"
  echo "       default route via   : $UPLINK"
  if [[ "$UPLINK" == "wlan0" ]]; then
    warn "The ONLY internet uplink is wlan0 (billabong)."
    warn "Turning wlan0 into an AP disconnects it from billabong and CUTS"
    warn "internet for this machine. Use the default (--lan) mode instead."
    echo
    read -r -p "   Still continue anyway? Type 'yes': " CONF
    [[ "$CONF" == "yes" ]] || { echo "   Aborted. Use --lan (the correct mode for this box)."; exit 0; }
  fi
  nmcli device disconnect wlan0 >/dev/null 2>&1 || true
  sleep 2
  nmcli connection delete "$CONN" >/dev/null 2>&1 || true
  # Create AP profile the reliable way (add, then modify the security section).
  nmcli connection add type wifi ifname wlan0 con-name "$CONN" ssid "$AP_SSID" \
    802-11-wireless.mode ap 802-11-wireless.band "${HOTSPOT_BAND:-bg}" \
    802-11-wireless.channel "${HOTSPOT_CHANNEL:-6}" \
    802-11-wireless.powersave 2 \
    ipv4.method manual ipv4.addresses "$AP_IP/$AP_CIDR" \
    ipv4.never-default yes ipv6.method disabled \
    >/dev/null 2>&1 || die "could not create AP profile"
  nmcli connection modify "$CONN" \
    +ipv4.addresses "$NC_LOGIN_IP/$AP_CIDR" \
    >/dev/null 2>&1 || die "could not add the second portal address"
  nmcli connection modify "$CONN" \
    802-11-wireless-security.key-mgmt wpa-psk \
    802-11-wireless-security.psk "$AP_PASS" >/dev/null 2>&1 \
    || die "could not set the WPA2 password"
  nmcli connection modify "$CONN" \
    connection.autoconnect yes connection.autoconnect-priority 500 \
    >/dev/null 2>&1 || true
  nmcli connection up "$CONN" >/dev/null 2>&1 || die "could not activate the AP"
  ok "closed AP '$AP_SSID' is up on $AP_IP (password: $AP_PASS)"
  echo "       Subnet 192.168.42.x is CLOSED: dnsmasq hands out leases and the"
  echo "       annualday-ap-fw FORWARD rule rejects traffic to/from the"
  echo "       internet - no internet sharing, by design."
  exit 0
fi

# ============================================== DEFAULT: LAN verify + card ===
step "Visitor connectivity (AnnualDay-Cloud AP)"
CON="$(active_wifi_con)"
SSID="$(wifi_ssid "$CON")"
WIP="$(wifi_ip)"

echo "       Wi-Fi network : ${B}${SSID:-none}${N}"
echo "       Pi address    : ${B}${WIP:-none}${N}"
if [[ -z "$WIP" ]]; then
  warn "wlan0 has no IP. Connect to Wi-Fi first:"
  echo "       nmcli device wifi list"
  echo "       nmcli device wifi connect \"$SSID\""
  exit 1
fi

step "Verifying visitors can reach the services on $WIP"
REACH=1
for entry in "nextcloud $NEXTCLOUD_PORT /status.php" "jellyfin $JELLYFIN_PORT /health" "uptime-kuma $KUMA_PORT /"; do
  set -- $entry
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 6 "http://$WIP:$2$3" 2>/dev/null)
  case "$code" in
    200|302) ok "$1 reachable at http://$WIP:$2" ;;
    *) warn "$1 returned $code at http://$WIP:$2 - check the container"; REACH=0 ;;
  esac
done

step "Internet uplink (must stay UP - do NOT touch eth0)"
echo "       default route: $(ip route show default | awk '/default/{print $3" dev "$5}')"
if [[ "$(ip route show default | awk '/default/{print $5}' | head -1)" == "wlan0" ]]; then
  warn "internet flows over wlan0 - that radio cannot host the visitor AP now."
  warn "This box is designed with eth0 as the uplink so wlan0 can be the AP."
else
  ok "internet uses eth0; wlan0 is host to the '$SSID' visitor AP."
fi

step "Visitor demo card"
if [[ "$CON" == "$CONN" ]]; then
  AP_HINT="Password: ${B}$AP_PASS${N}"
else
  AP_HINT="same network this computer is on - no password"
fi
cat <<EOF

${B}==============================================================${N}
${B}   VISITOR DEMO CARD${N}
${B}==============================================================${N}

  ${B}1. Join the demo Wi-Fi${N}
     Network : ${B}${SSID:-AnnualDay-Cloud}${N}
     ${AP_HINT}
     Join QR : $ROOT/portal/qr/wifi.png

  ${B}2. Open the welcome page (any browser)${N}
     ${B}http://$MHOST${N}
     ${Y}iPhone/iPad? Use http://$WIP instead - iOS will not
     resolve .local names.${N}
     ${Y}Android: if .local does not load, turn Private DNS OFF or use the IP;
     mobile data can stay on.${N}

  ${B}3. Tap "Get my account" on that page${N}
     Each visitor gets a ${B}different username and 4-digit PIN${N},
     created on the spot. The same login opens Files and Films.
     Files are private: no other visitor can open them.

  ${B}No internet account, no cloud vendor. Your files stay on this computer.${N}
${B}==============================================================${N}

EOF

if (( REACH )); then
  echo "${G}Ready for visitors on '$SSID' (password: $AP_PASS).${N}"
else
  warn "Some services are not answering yet - run scripts/04-deploy.sh then re-check."
fi