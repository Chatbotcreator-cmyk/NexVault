#!/usr/bin/env bash
# ==============================================================================
#  01-preflight-check.sh  --  NexVault
#
#  Runs as a NORMAL user. Makes no changes. Prints a pass/fail report and exits
#  non-zero if anything blocks the exhibition.
#
#  Usage: bash scripts/01-preflight-check.sh [--quiet]
# ==============================================================================
set -uo pipefail

QUIET=0
[[ "${1:-}" == "--quiet" ]] && QUIET=1

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
# shellcheck source=../config/project.env
[[ -f "$ROOT/config/project.env" ]] && source "$ROOT/config/project.env"

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
PASS=0; FAIL=0; WARN=0
p() { ((PASS++)); printf '%s[PASS]%s %s\n' "$G" "$N" "$*"; }
f() { ((FAIL++)); printf '%s[FAIL]%s %s\n' "$R" "$N" "$*"; }
w() { ((WARN++)); printf '%s[WARN]%s %s\n' "$Y" "$N" "$*"; }
s() { (( QUIET )) || printf '       %s\n' "$*"; }

echo "${B}==============================================================${N}"
echo "${B} NexVault - Preflight Check${N}"
echo "${B} $(date -Is)${N}"
echo "${B}==============================================================${N}"

# ---------------------------------------------------------------- 1. platform
echo; echo "${B}1. Platform${N}"
ARCH="$(uname -m)"
if [[ "$ARCH" == "aarch64" ]]; then p "64-bit ARM (aarch64) - matches Docker arm64 images"
else f "arch is '$ARCH'; expected aarch64"; fi

MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo unknown)"
if [[ "$MODEL" == *"Raspberry Pi 5"* ]]; then
  p "Hardware: $MODEL"
  s "RPi 5 = quad Cortex-A76 @ up to 2.4 GHz"
else
  w "Not a Pi 5: $MODEL"
fi

CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
DEBVER="$(. /etc/os-release && echo "$VERSION_ID")"
s "OS: Debian $DEBVER ($CODENAME), kernel $(uname -r)"
if [[ "$DEBVER" == "13" ]]; then
  w "Debian 13 (trixie) is newer than CasaOS officially targets."
  s "CasaOS install may refuse; Portainer fallback is prepared."
fi

# ------------------------------------------------------------------- 2. memory
echo; echo "${B}2. Memory & CPU${N}"
MEM_MIB="$(awk '/MemTotal/{print $2}' /proc/meminfo)"
MEM_GIB=$(( MEM_MIB / 1024 ))
s "RAM: ${MEM_GIB} GiB   |   CPU: $(nproc) cores"
if (( MEM_GIB >= 7 )); then
  p "8 GiB class RAM - comfortable for the full stack"
elif (( MEM_GIB >= 3 )); then
  w "Only ${MEM_GIB} GiB RAM (brief assumed 8 GB)."
  s "Stack is capped via mem_limit; expect tight-but-workable."
  s "Jellyfin transcoding is the biggest consumer - keep demo clips 1080p."
else
  f "Only ${MEM_GIB} GiB RAM - not enough for Nextcloud + Jellyfin"
fi
if swapon --show --noheadings | grep -q .; then
  p "Swap active: $(swapon --show=NAME,SIZE --noheadings | tr -s ' ' | tr '\n' ' ')"
else
  w "No swap configured - a memory spike will trigger the OOM killer"
fi

# ----------------------------------------------------------------- 3. storage
echo; echo "${B}3. Storage${N}"
ROOT_SRC="$(findmnt -no SOURCE /)"
ROOT_FS="$(findmnt -no FSTYPE /)"
ROOT_AVAIL_GB="$(df -BG --output=avail / | tail -1 | tr -dc '0-9')"
s "Root: $ROOT_SRC ($ROOT_FS), ${ROOT_AVAIL_GB} GB free"
if [[ "$ROOT_SRC" == /dev/mmcblk* ]]; then
  w "Root filesystem is the SD card."
  s "SD cards are slow and wear out under sustained Docker/Nextcloud writes."
  s "Recommend: external SSD, then re-run scripts/02-setup-storage.sh"
fi
EXTERNAL=0
while read -r _name _size _type _mount _model; do
  if [[ -z "${_name:-}" || "$_name" == "loop"* ]]; then continue; fi
  if [[ "$_type" == "disk" && "$_mount" == "" && "$_name" != "mmcblk0" && "$_name" != "zram0" ]]; then
    EXTERNAL=1; s "External disk found: $_name $_size ($_model)"
  fi
done < <(lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,MODEL 2>/dev/null)
if (( EXTERNAL )); then p "External storage available for /srv/annualday"
elif [[ "$ROOT_SRC" == /dev/mmcblk* ]]; then w "No external SSD - data will live on SD"
else p "Data volume mounted outside SD"; fi

if (( ROOT_AVAIL_GB < 12 )); then
  f "Only ${ROOT_AVAIL_GB} GB free on / - Docker images alone need ~6-8 GB"
  w "  Free space with: sudo apt-get clean && sudo apt-get autoremove --purge"
fi

# ------------------------------------------------------------------ 4. docker
echo; echo "${B}4. Docker & Compose${N}"
if command -v docker >/dev/null 2>&1; then
  p "docker: $(docker --version)"
  if docker compose version >/dev/null 2>&1; then
    p "compose v2: $(docker compose version --short 2>/dev/null)"
  else
    f "Compose v2 plugin missing"
    s "Fix: sudo apt-get install docker-compose-plugin"
  fi
  if systemctl is-active --quiet docker; then p "docker.service running"
  else f "docker.service not running (sudo systemctl start docker)"; fi
  if systemctl is-enabled --quiet docker 2>/dev/null; then p "docker enabled at boot"
  else w "docker not enabled at boot (sudo systemctl enable docker)"; fi
  if docker info >/dev/null 2>&1; then p "docker daemon reachable by current user"
  else
    if id -nG 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
      w "In docker group but daemon unreachable - re-login or run: newgrp docker"
    else
      w "Cannot talk to the daemon without sudo."
      s "Fix: sudo usermod -aG docker $USER  (then re-login)"
    fi
  fi
else
  f "Docker not installed - run: sudo bash scripts/00-bootstrap-root.sh"
fi

# ------------------------------------------------------------------ 5. casaos
echo; echo "${B}5. CasaOS dashboard${N}"
if command -v casaos >/dev/null 2>&1; then
  p "casaos: $(casaos version 2>/dev/null | head -1 || echo installed)"
  for u in casaos casaos-app-management; do
    st="$(systemctl is-enabled "$u" 2>/dev/null || echo not-found)"
    if [[ "$st" == "enabled" ]]; then p "$u enabled at boot"
    elif [[ "$st" == "not-found" ]]; then s "$u unit not present"
    else w "$u is '$st' (sudo systemctl enable $u)"; fi
  done
  if ss -tln 2>/dev/null | grep -q ':80 '; then p "Port 80 listening (CasaOS web UI)"
  else w "Nothing on :80 - CasaOS web UI not up"; fi
else
  w "CasaOS not installed."
  s "Fallback dashboard: docker/docker-compose.portainer.yml"
fi

# ----------------------------------------------------------------- 6. network
echo; echo "${B}6. Network${N}"
LAN_IP="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}' | grep -vE '^(docker|br-|veth|lo)' | awk '{print $2}' | cut -d/ -f1 | head -1)"
s "Primary address: ${LAN_IP:-none}"
if [[ -n "$LAN_IP" ]]; then p "Uplink address present"; else f "No global IPv4 address"; fi

if ip link show wlan0 >/dev/null 2>&1; then
  if nmcli -t -f DEVICE,TYPE,MODE dev 2>/dev/null | awk -F: '$1=="wlan0"{print $3}' | grep -qqi '^ap$'; then
    p "wlan0 is in Access-Point mode (visitors can connect)"
  elif nmcli -t -f DEVICE,STATE dev 2>/dev/null | awk -F: '$1=="wlan0"{print $2}' | grep -qi connected; then
    w "wlan0 is a station (client), not an access point."
    s "For the exhibition run: bash scripts/03-wifi-hotspot.sh"
  else
    w "wlan0 exists but is disconnected."
    s "For the exhibition run: bash scripts/03-wifi-hotspot.sh"
  fi
  if rfkill list 2>/dev/null | grep -A1 'Wireless LAN' | grep -q 'Hard blocked: yes'; then
    f "Wi-Fi radio is hard-blocked (rfkill) - run: sudo rfkill unblock wifi"
  fi
  s "Detected networks: $(nmcli -t -f SSID dev wifi list 2>/dev/null | wc -l)"
else
  f "No wlan0 interface - visitor Wi-Fi demo impossible"
fi

# -------------------------------------------------------------- 7. host ports
echo; echo "${B}7. Host ports (must be free before deploy)${N}"
declare -A PORTS=(
  [NEXTCLOUD_PORT]=Nextcloud [JELLYFIN_PORT]=Jellyfin
  [KUMA_PORT]="Uptime Kuma" [PIHOLE_WEB_PORT]=Pi-hole [PORTAL_PORT]="Demo portal"
)
for key in "${!PORTS[@]}"; do
  port="${!key}"
  [[ -z "$port" ]] && continue
  if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}\$"; then
    w "Port $port (${PORTS[$key]}) already in use"
  else
    p "Port $port free (${PORTS[$key]})"
  fi
done

# ------------------------------------------------------------- 8. project fs
echo; echo "${B}8. Project files${N}"
for f in config/project.env docker/docker-compose.yml config/secrets.env; do
  if [[ -f "$ROOT/$f" ]]; then p "$f present"
  elif [[ "$f" == config/secrets.env ]]; then w "$f missing - run scripts/02-setup-storage.sh"
  else f "$f missing"; fi
done
[[ -d "${DATA_ROOT:-/srv/annualday}" ]] && p "${DATA_ROOT:-/srv/annualday} exists" \
  || w "${DATA_ROOT:-/srv/annualday} not created yet - run scripts/02-setup-storage.sh"

# -------------------------------------------------------------------- summary
echo; echo "${B}==============================================================${N}"
printf '%sResult:%s %d passed, %d warnings, %d failures\n' "$B" "$N" "$PASS" "$WARN" "$FAIL"
echo "${B}==============================================================${N}"
if (( FAIL == 0 )); then
  echo "${G}No blockers. Proceed to:${N} bash scripts/04-deploy.sh && bash scripts/05-healthcheck.sh"
  exit 0
else
  echo "${R}Blocked. Resolve the [FAIL] items above first (item 1-4 need sudo).${N}"
  exit 1
fi