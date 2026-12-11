#!/usr/bin/env bash
# ==============================================================================
#  00-bootstrap-root.sh  --  NexVault
#
#  The ONLY script that must run as root. It performs every privileged step:
#    1. system check (64-bit, arch, RAM, storage)
#    2. apt update / full-upgrade
#    3. Docker CE + Compose v2 plugin, enabled at boot, user in docker group
#    4. CasaOS dashboard, enabled at boot (with graceful fallback)
#    5. log-size caps so an SD card cannot be filled by journal spam
#
#  Usage:
#    sudo bash scripts/00-bootstrap-root.sh                 # full run
#    sudo bash scripts/00-bootstrap-root.sh --skip-casaos   # docker only
#    sudo bash scripts/00-bootstrap-root.sh --no-upgrade    # no apt upgrade
#
#  Idempotent: safe to re-run.
# ==============================================================================
set -euo pipefail

SKIP_CASAOS=0
DO_UPGRADE=1
for arg in "$@"; do
  case "$arg" in
    --skip-casaos) SKIP_CASAOS=1 ;;
    --no-upgrade)  DO_UPGRADE=0 ;;
    -h|--help)     sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

# ---- pretty output ----------------------------------------------------------
if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; C=$'\033[36m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
step() { echo; echo "${B}${C}==> $*${N}"; }
ok()   { echo "${G}    [ok]${N} $*"; }
warn() { echo "${Y}    [warn]${N} $*"; }
die()  { echo "${R}    [FAIL]${N} $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Must run as root. Use: sudo bash $0"

step "1/5  System verification"
ARCH="$(uname -m)"
CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
DEBIAN="$(. /etc/os-release && echo "$VERSION_ID")"
MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo 'unknown')"
echo "    model      : $MODEL"
echo "    arch       : $ARCH"
echo "    os         : Debian $DEBIAN ($CODENAME)"
echo "    kernel     : $(uname -r)"
echo "    ram        : $(awk '/MemTotal/{printf "%.1f GiB", $2/1048576}' /proc/meminfo)"
echo "    root fs    : $(findmnt -no SOURCE,FSTYPE /)"
echo "    free space : $(df -h --output=avail / | tail -1 | tr -d ' ')"

[[ "$ARCH" == "aarch64" ]] && ok "64-bit ARM (aarch64) confirmed" \
  || warn "arch is '$ARCH', expected aarch64. arm64 images may not exist."
[[ "$ARCH" == "aarch64" ]] || { [[ "$ARCH" == "armv7l" ]] && die "32-bit Pi: this stack needs aarch64."; }

# Warn loudly about the two mismatches against the original project brief.
MEM_GIB="$(awk '/MemTotal/{printf "%d", $2/1048576}' /proc/meminfo)"
if (( MEM_GIB < 6 )); then
  warn "Only ${MEM_GIB} GiB RAM. The brief assumed 8 GB."
  warn "Stack is tuned for this (see vault/01-Architecture-and-Hardware.md)."
  warn "For a smoother live demo, see the 8 GB upgrade note in that same file."
fi
if findmnt -no SOURCE / | grep -q '^/dev/mmcblk'; then
  warn "Root filesystem is the SD CARD - no external SSD detected."
  warn "Docker layers + Nextcloud data will live on slow, wear-prone SD."
  warn "Attach the SSD and re-run scripts/02-setup-storage.sh (see runbook)."
fi

step "2/5  Package lists and upgrade"
export DEBIAN_FRONTEND=noninteractive
if (( DO_UPGRADE )); then
  apt-get update -y
  # full-upgrade rather than upgrade: needed for kernel/ABI transitions on trixie
  apt-get -y -o Dpkg::Options::=--force-confold full-upgrade
  apt-get -y autoremove --purge
  apt-get autoclean -y
  ok "apt update + full-upgrade complete"
else
  apt-get update -y
  ok "apt update complete (upgrade skipped by flag)"
fi

step "3/5  Docker CE + Compose v2"
if command -v docker >/dev/null 2>&1; then
  ok "Docker already present: $(docker --version)"
else
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
    "$(dpkg --print-architecture)" "$CODENAME" > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  if apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
    ok "Docker CE installed from the official Docker repository"
  else
    warn "Official repo install failed for '$CODENAME' - using get.docker.com"
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh
    rm -f /tmp/get-docker.sh
  fi
fi

systemctl enable --now docker
systemctl enable --now containerd
ok "docker.service enabled at boot"

# Docker Compose v2 must be the "docker compose" subcommand (v1 is EOL).
if docker compose version >/dev/null 2>&1; then
  ok "Compose v2 present: $(docker compose version | head -1)"
else
  die "docker compose (v2) missing - plugin install failed. Aborting."
fi

# Convenience group for non-root use. WARNING documented in the vault: members
# of the `docker` group are effectively root on this machine.
TARGET_USER="${SUDO_USER:-${USER:-makerspace}}"
if id "$TARGET_USER" >/dev/null 2>&1; then
  getent group docker >/dev/null || groupadd docker
  if id -nG "$TARGET_USER" | tr ' ' '\n' | grep -qx docker; then
    ok "User '$TARGET_USER' already in docker group"
  else
    usermod -aG docker "$TARGET_USER"
    ok "Added '$TARGET_USER' to docker group (re-login or 'newgrp docker')"
  fi
else
  warn "Target user '$TARGET_USER' not found; skipping group add"
fi

step "4/5  CasaOS dashboard"
if (( SKIP_CASAOS )); then
  warn "Skipped by --skip-casaos"
elif command -v casaos >/dev/null 2>&1; then
  ok "CasaOS already installed"
else
  # Official CasaOS install command (https://casaos.io).
  warn "CasaOS officially targets Debian 12 / Ubuntu / Raspberry Pi OS."
  warn "This host is Debian $DEBIAN ($CODENAME) - the install may refuse."
  warn "If it fails, this is expected: fall back to Portainer:"
  warn "  cd ~/annualday-cloud/docker && docker compose -f docker-compose.portainer.yml up -d"
  set +e
  curl -fsSL https://get.casaos.io -o /tmp/casaos-install.sh
  if [[ -s /tmp/casaos-install.sh ]]; then
    bash /tmp/casaos-install.sh
    CASA_RC=$?
  else
    CASA_RC=1
    warn "Could not download casaos install script (try https://get.casaos.io)"
  fi
  rm -f /tmp/casaos-install.sh
  set -e
  if (( CASA_RC == 0 )); then
    ok "CasaOS installed"
  else
    warn "CasaOS install returned $CASA_RC - continue with Portainer fallback"
  fi
fi

# Autostart: enable every CasaOS unit that actually exists on this box.
for unit in casaos casaos-app-management casaos-user-service; do
  if systemctl list-unit-files "${unit}.service" 2>/dev/null | grep -q "^${unit}.service"; then
    systemctl enable --now "$unit" && ok "enabled ${unit}.service"
  fi
done
systemctl is-enabled docker >/dev/null && ok "verified: docker starts on boot"

step "5/5  Journald caps (protects the SD card)"
# Without this, systemd can happily write GBs of logs onto a 29 GB SD card.
if [[ ! -f /etc/systemd/journald.conf.d/10-size-limit.conf ]]; then
  mkdir -p /etc/systemd/journald.conf.d
  cat > /etc/systemd/journald.conf.d/10-size-limit.conf <<'EOF'
[Journal]
SystemMaxUse=50M
RuntimeMaxUse=20M
MaxRetentionSec=1week
EOF
  systemctl restart systemd-journald
  ok "journald capped at 50 MB"
else
  ok "journald cap already in place"
fi

# Docker daemon log size, same reason.
if [[ ! -f /etc/docker/daemon.json ]]; then
  mkdir -p /etc/docker
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
  systemctl restart docker
  ok "docker log rotation configured (3 x 10 MB per container)"
else
  ok "/etc/docker/daemon.json already exists - left untouched"
fi

echo
echo "${B}${G}Bootstrap complete.${N}"
echo
echo "Next steps (as your normal user, no sudo needed after 'newgrp docker'):"
echo "  bash scripts/01-preflight-check.sh      # re-verify"
echo "  bash scripts/02-setup-storage.sh        # data dirs + SSD detection"
echo "  bash scripts/03-wifi-hotspot.sh         # visitor Wi-Fi"
echo "  bash scripts/04-deploy.sh               # start the stack"
echo "  bash scripts/05-healthcheck.sh          # verify"