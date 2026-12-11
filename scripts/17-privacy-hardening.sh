#!/usr/bin/env bash
# ==============================================================================
#  17-privacy-hardening.sh  --  NexVault security & privacy pass
#
#  Idempotent: safe to re-run after a reinstall or an image upgrade.
#
#    nextcloud  real client IPs (brute-force throttle per device), no user
#               enumeration, no federation/lookup server, password-protected
#               links, no app store, short remember-me, profiles off
#    jellyfin   visitors cannot publish share links or remote-control other
#               devices; Quick Connect off; real client IPs
#    host       nftables guard (visitor Wi-Fi may use DHCP/DNS/web only -
#               never SSH), rpcbind off, sshd hardening, fail2ban,
#               client isolation on the visitor AP
#
#  NEVER touches eth0 addressing. SSH stays open on the wired side.
#
#  Usage:  bash scripts/17-privacy-hardening.sh [nextcloud|jellyfin|host|all]
# ==============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"
set -a; source "$ROOT/docker/.env"; [[ -f "$ROOT/config/secrets.env" ]] && source "$ROOT/config/secrets.env"; set +a

WHAT="${1:-all}"
AP_CON="${AP_CONNECTION:-annualday-ap}"
AP_IF="${AP_IFACE:-wlan0}"
AP_NET="${AP_SUBNET:-192.168.42.0/24}"
FRONTEND_NET="${FRONTEND_SUBNET:-172.18.0.0/16}"

ok()   { printf '    \033[32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m[warn]\033[0m %s\n' "$*"; }
step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
dk()   { if docker info >/dev/null 2>&1; then docker "$@"; else sg docker -c "docker $(printf '%q ' "$@")"; fi; }
occ()  { dk exec -u www-data ad_nextcloud php occ "$@" 2>&1; }

# ------------------------------------------------------------------ nextcloud --
harden_nextcloud() {
  step "Nextcloud: real client IPs behind the NexVault gateway"
  # The gateway overwrites X-Forwarded-For with the TCP peer address, so the
  # header cannot be spoofed by a visitor. Trust only the internal frontend net.
  occ config:system:set trusted_proxies 0 --value="$FRONTEND_NET" >/dev/null && ok "trusted_proxies = $FRONTEND_NET"
  occ config:system:set forwarded_for_headers 0 --value=HTTP_X_FORWARDED_FOR >/dev/null && ok "forwarded_for_headers = X-Forwarded-For"
  occ config:system:set auth.bruteforce.protection.enabled --type=boolean --value=true >/dev/null && ok "brute-force protection on (per device now)"

  step "Nextcloud: visitors cannot discover each other"
  occ config:app:set core shareapi_allow_share_dialog_user_enumeration --value=no >/dev/null
  occ config:app:set core shareapi_restrict_user_enumeration_full_match --value=no >/dev/null
  occ config:app:set core shareapi_restrict_user_enumeration_to_group --value=yes >/dev/null
  occ config:app:set core shareapi_restrict_user_enumeration_to_phone --value=no >/dev/null
  ok "share dialog / contacts menu never list or confirm other usernames"
  occ config:app:set core shareapi_allow_resharing --value=no >/dev/null && ok "no re-sharing"
  occ config:app:set core shareapi_enforce_links_password --value=yes >/dev/null && ok "public links require a password"
  occ config:app:set core shareapi_expire_date_enforced --value=yes >/dev/null
  occ config:app:set core shareapi_default_expire_date --value=yes >/dev/null
  occ config:app:set core shareapi_expire_after_n_days --value=1 >/dev/null && ok "public links expire after 1 day"
  occ config:system:set profile.enabled --type=boolean --value=false >/dev/null && ok "public profile pages off"

  step "Nextcloud: nothing leaves the Pi"
  occ config:app:set files_sharing outgoing_server2server_share_enabled --value=no >/dev/null
  occ config:app:set files_sharing incoming_server2server_share_enabled --value=no >/dev/null
  occ config:app:set files_sharing lookupServerEnabled --value=no >/dev/null
  occ config:app:set files_sharing lookupServerUploadEnabled --value=no >/dev/null
  occ config:system:set gs.enabled --type=boolean --value=false >/dev/null
  occ config:system:set has_internet_connection --type=boolean --value=false >/dev/null
  ok "federation + lookup server off, no outbound 'phone home' checks"
  for app in sharebymail lookup_server_connector federatedfilesharing app_api; do
    occ app:disable "$app" >/dev/null 2>&1 && ok "app disabled: $app" || true
  done
  occ config:system:set appstoreenabled --type=boolean --value=false >/dev/null && ok "app store off (admins cannot pull code from the internet)"

  step "Nextcloud: sessions"
  occ config:system:set remember_login_cookie_lifetime --type=integer --value=86400 >/dev/null && ok "remember-me lasts 1 day (one exhibition)"
  occ config:system:set session_keepalive --type=boolean --value=true >/dev/null
  occ config:system:set token_auth_enforced --type=boolean --value=false >/dev/null
  occ config:system:set loglevel --type=integer --value=2 >/dev/null && ok "log level = warnings (no PIN or request bodies logged)"
}

# ------------------------------------------------------------------- jellyfin --
jf_token() {
  curl -s -X POST "http://127.0.0.1:${JELLYFIN_PORT}/Users/AuthenticateByName" \
    -H 'Content-Type: application/json' \
    -H 'Authorization: MediaBrowser Client="nexvault-harden", Device="cli", DeviceId="nexvault-harden", Version="1"' \
    -d "$(python3 -c 'import json,os;print(json.dumps({"Username":os.environ["JELLYFIN_ADMIN_USER"],"Pw":os.environ["JELLYFIN_ADMIN_PASSWORD"]}))')" \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["AccessToken"])' 2>/dev/null
}
harden_jellyfin() {
  step "Jellyfin: visitor accounts"
  local tok; tok="$(jf_token)"
  [[ -n "$tok" ]] || { warn "could not log in as the Jellyfin admin - skipped"; return; }
  JF_TOK="$tok" JF_URL="http://127.0.0.1:${JELLYFIN_PORT}" FRONT="$FRONTEND_NET" python3 - <<'PY'
import json, os, urllib.request
url, tok = os.environ["JF_URL"], os.environ["JF_TOK"]
H = {"Authorization": f'MediaBrowser Token="{tok}"', "Content-Type": "application/json"}
def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url + path, data=data, headers=H, method=method)
    with urllib.request.urlopen(req, timeout=20) as r:
        raw = r.read()
        return json.loads(raw) if raw else None
n = 0
for u in call("GET", "/Users"):
    p = u["Policy"]
    if p.get("IsAdministrator"):
        continue
    want = {"IsHidden": True, "EnablePublicSharing": False, "EnableSharedDeviceControl": False,
            "EnableRemoteControlOfOtherUsers": False, "EnableContentDeletion": False,
            "EnableCollectionManagement": False, "EnableSubtitleManagement": False,
            "EnableLyricManagement": False, "LoginAttemptsBeforeLockout": 10}
    if any(p.get(k) != v for k, v in want.items()):
        p.update(want)
        call("POST", f"/Users/{u['Id']}/Policy", p)
        n += 1
print(f"    [ok] visitor policies tightened ({n} updated): hidden from login screen, no public share links, no remote control, cannot delete media")
cfg = call("GET", "/System/Configuration")
if cfg.get("QuickConnectAvailable"):
    cfg["QuickConnectAvailable"] = False
    call("POST", "/System/Configuration", cfg)
print("    [ok] Quick Connect off")
net = call("GET", "/System/Configuration/network")
changed = False
if os.environ["FRONT"] not in (net.get("KnownProxies") or []):
    net["KnownProxies"] = [os.environ["FRONT"]]; changed = True
if net.get("EnableUPnP") or net.get("EnableRemoteAccess"):
    net["EnableUPnP"] = False; net["EnableRemoteAccess"] = False; changed = True
if changed:
    call("POST", "/System/Configuration/network", net)
print("    [ok] real client IPs (KnownProxies), UPnP and remote access off")
PY
}

# ----------------------------------------------------------------------- host --
SUDO() { if [[ $EUID -eq 0 ]]; then "$@"; else sudo "$@"; fi; }
harden_host() {
  step "Host firewall: visitor Wi-Fi gets DHCP, DNS and the web apps - nothing else"
  SUDO install -d -m 755 /etc/nexvault
  SUDO tee /etc/nexvault/firewall.nft >/dev/null <<EOF
# NexVault host guard. Own table: never flushes Docker's rules.
table inet nexvault
delete table inet nexvault
table inet nexvault {
  chain input {
    type filter hook input priority filter - 5; policy accept;
    iifname "lo" accept
    ct state established,related accept
    # Visitor access point: allow-list only. Web apps arrive through Docker's
    # DNAT (forward path), so they are not affected by this chain.
    iifname "$AP_IF" udp dport { 67, 53, 5353 } accept
    iifname "$AP_IF" tcp dport 53 accept
    iifname "$AP_IF" icmp type { echo-request, destination-unreachable, time-exceeded } limit rate 20/second accept
    iifname "$AP_IF" meta l4proto ipv6-icmp accept
    iifname "$AP_IF" tcp dport { 80, 3001, 8080, 8088, 8096 } accept
    iifname "$AP_IF" udp dport 7359 accept
    iifname "$AP_IF" counter drop
    # Wired/admin side: SSH + web stay open; legacy RPC is closed everywhere.
    tcp dport 111 drop
    udp dport 111 drop
  }
}
EOF
  SUDO nft -f /etc/nexvault/firewall.nft && ok "nftables table inet nexvault loaded"
  SUDO tee /etc/systemd/system/nexvault-firewall.service >/dev/null <<'EOF'
[Unit]
Description=NexVault host firewall (visitor Wi-Fi allow-list)
After=network-pre.target
Before=network.target
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nexvault/firewall.nft
ExecStop=/usr/sbin/nft delete table inet nexvault

[Install]
WantedBy=multi-user.target
EOF
  SUDO systemctl daemon-reload && SUDO systemctl enable nexvault-firewall.service >/dev/null 2>&1 && ok "firewall restored at every boot"

  step "Unused network services"
  if systemctl list-unit-files rpcbind.service >/dev/null 2>&1; then
    SUDO systemctl disable --now rpcbind.socket rpcbind.service >/dev/null 2>&1
    SUDO systemctl mask rpcbind.socket rpcbind.service >/dev/null 2>&1
    ok "rpcbind (port 111) stopped and masked"
  fi

  step "SSH hardening (wired side only; visitor Wi-Fi is blocked above)"
  SUDO tee /etc/ssh/sshd_config.d/10-nexvault.conf >/dev/null <<'EOF'
# NexVault hardening. Password login stays ON for the operator's laptop.
PermitRootLogin no
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
MaxStartups 5:50:20
ClientAliveInterval 300
ClientAliveCountMax 2
AllowAgentForwarding no
PermitEmptyPasswords no
EOF
  if SUDO sshd -t; then SUDO systemctl reload ssh 2>/dev/null || SUDO systemctl reload sshd; ok "sshd: no root login, no X11, 3 tries, 30 s grace (existing sessions untouched)"
  else warn "sshd -t failed - drop-in removed"; SUDO rm -f /etc/ssh/sshd_config.d/10-nexvault.conf; fi

  step "fail2ban for SSH"
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -q fail2ban python3-systemd >/dev/null 2>&1 \
      && ok "fail2ban installed" || warn "fail2ban install failed (no internet?)"
  fi
  if command -v fail2ban-client >/dev/null 2>&1; then
    SUDO tee /etc/fail2ban/jail.d/nexvault.local >/dev/null <<'EOF'
[DEFAULT]
backend  = systemd
bantime  = 15m
findtime = 10m
maxretry = 5
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
EOF
    SUDO systemctl enable --now fail2ban >/dev/null 2>&1; SUDO systemctl restart fail2ban
    sleep 2; SUDO fail2ban-client status sshd >/dev/null 2>&1 && ok "fail2ban guarding sshd (5 failures / 10 min -> 15 min ban)" || warn "fail2ban sshd jail not active"
  fi

  step "Visitor access point: client isolation"
  local cur; cur="$(nmcli -g 802-11-wireless.ap-isolation connection show "$AP_CON" 2>/dev/null)"
  if [[ "$cur" != "1" && "$cur" != "true" && "$cur" != "yes" ]]; then
    SUDO nmcli connection modify "$AP_CON" 802-11-wireless.ap-isolation 1 \
      && SUDO nmcli connection up "$AP_CON" >/dev/null \
      && ok "phones on $AP_CON can no longer reach each other (AP restarted)" \
      || warn "could not enable AP isolation"
  else ok "client isolation already on"; fi

  step "Secret files"
  chmod 600 "$ROOT/config/secrets.env" "$ROOT/docker/.env" 2>/dev/null
  chmod 640 "$ROOT/config/project.env" 2>/dev/null
  chmod 700 "$ROOT/config" 2>/dev/null
  ok "config/ is owner-only"
}

case "$WHAT" in
  nextcloud) harden_nextcloud ;;
  jellyfin)  harden_jellyfin ;;
  host)      harden_host ;;
  all)       harden_nextcloud; harden_jellyfin; harden_host ;;
  *) echo "usage: $0 [nextcloud|jellyfin|host|all]"; exit 2 ;;
esac
echo
