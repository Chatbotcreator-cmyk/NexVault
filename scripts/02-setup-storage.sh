#!/usr/bin/env bash
# ==============================================================================
#  02-setup-storage.sh  --  NexVault
#
#  Creates the data tree, generates secrets, and (if an external SSD is
#  attached) mounts it at ${DATA_ROOT} with a persistent fstab entry by UUID.
#
#  Needs root ONLY for: creating ${DATA_ROOT} under /srv, writing /etc/fstab,
#  and chown of the mount point. Everything else works unprivileged if
#  DATA_ROOT already exists and is owned by you.
#
#  Usage:  sudo bash scripts/02-setup-storage.sh          # full
#          bash scripts/02-setup-storage.sh               # secrets only
#          sudo bash scripts/02-setup-storage.sh --remount # re-run on SSD plug-in
# ==============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"

REMOUNT=0
if [[ "${1:-}" == "--remount" ]]; then REMOUNT=1; fi

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
step() { echo; echo "${B}== $*${N}"; }
ok()   { echo "${G}   [ok]${N} $*"; }
warn() { echo "${Y}   [warn]${N} $*"; }
die()  { echo "${R}   [FAIL]${N} $*" >&2; exit 1; }

# ============================================================ 1. secrets file
step "1. Generating secrets (idempotent - existing values are kept)"
SECRETS="$ROOT/config/secrets.env"
gen() { openssl rand -hex 24; }

# The current LAN address. Nextcloud refuses requests whose Host header is not
# in TRUSTED_DOMAINS, so this has to be the real address, not a guess.
LAN_IP="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}' | grep -vE '^(docker|br-|veth|lo)' | awk '{print $2}' | cut -d/ -f1 | head -1)"
AP_IP=192.168.42.1
# If the visitor AP is already up, trust its live address instead of the default.
LIVE_AP_IP="$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
[[ -n "$LIVE_AP_IP" ]] && AP_IP="$LIVE_AP_IP"
[[ -z "$LAN_IP" ]] && warn "No global IPv4 address found yet" || true

# This script is normally run under sudo, so `id -u` returns 0. The PUID/PGID
# that Jellyfin runs as, and the owner of secrets.env, must be the HUMAN user's
# ids - otherwise the container writes root-owned files the user cannot read.
TARGET_USER="${SUDO_USER:-$(stat -c %U "$ROOT")}"
TARGET_UID="${SUDO_UID:-$(id -u "$TARGET_USER")}"
TARGET_GID="${SUDO_GID:-$(id -g "$TARGET_USER")}"
echo "       target user: $TARGET_USER ($TARGET_UID:$TARGET_GID)"

touch "$SECRETS"; chmod 600 "$SECRETS"
set_value() {  # set_value KEY GENERATOR [DEFAULT]
  local key="$1" gencmd="$2" default="${3:-}"
  if grep -qE "^${key}=" "$SECRETS" 2>/dev/null; then
    echo "       $key already set (kept)"
    return 0
  fi
  local val="$default"
  if [[ -z "$val" ]]; then val="$(eval "$gencmd")"; fi
  # Quote anything with whitespace. Without this, TRUSTED_DOMAINS
  # ("127.0.0.1 localhost ...") becomes an unquoted multi-word assignment, and
  # 'localhost' is then executed as a command when the file is sourced.
  if [[ "$val" =~ [[:space:]] ]]; then
    printf '%s="%s"\n' "$key" "$val" >> "$SECRETS"
  else
    printf '%s=%s\n' "$key" "$val" >> "$SECRETS"
  fi
  echo "       $key written"
}
set_value POSTGRES_PASSWORD      'gen'
set_value REDIS_PASSWORD         'gen'
set_value NEXTCLOUD_ADMIN_PASSWORD 'gen'
set_value NEXTCLOUD_ADMIN_USER    '' 'admin'
set_value TRUSTED_DOMAINS         '' "127.0.0.1 localhost $(hostname) ${LAN_IP} ${AP_IP}"
set_value PUID                    '' "$TARGET_UID"
set_value PGID                    '' "$TARGET_GID"
set_value TZ                      '' "$(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)"
set_value KUMA_ADMIN_USER        '' 'admin'
set_value KUMA_ADMIN_PASSWORD    'gen'
set_value JELLYFIN_ADMIN_USER    '' 'admin'
set_value JELLYFIN_ADMIN_PASSWORD 'gen'
chmod 600 "$SECRETS"
# Owned by the human, not root: every later script runs unprivileged.
chown "$TARGET_UID:$TARGET_GID" "$SECRETS"
ok "$SECRETS (mode 600, owned by $TARGET_USER)"

# Prove the file is valid shell BEFORE anything downstream sources it.
if bash -n "$SECRETS" 2>/tmp/secrets-syntax.err; then
  ok "secrets.env parses cleanly"
else
  sed 's/^/       /' /tmp/secrets-syntax.err >&2
  die "generated secrets.env is not valid shell. Delete it and re-run."
fi

# Regenerate the demo account password every exhibition run? No - keep it
# stable so a printed demo card stays valid; print it at the end instead.
# shellcheck disable=SC1090
source "$SECRETS"
ok "Nextcloud admin user : $NEXTCLOUD_ADMIN_USER"
echo "       Nextcloud admin pass: (in config/secrets.env)"
ok "Trusted domains      : $TRUSTED_DOMAINS"

# ========================================================== 2. storage device
step "2. Storage device detection"
find_ssd() {
  # Explicit UUID wins.
  if [[ -n "$SSD_UUID" ]]; then
    lsblk -no UUID "$SSD_UUID" >/dev/null 2>&1 && { echo "$SSD_UUID"; return 0; }
    return 1
  fi
  # Otherwise: first whole disk that is not the SD card and not mounted.
  lsblk -dno NAME,TRAN | while read -r name tran; do
    if [[ "$name" == "mmcblk0" || "$name" =~ ^loop || "$name" == "zram0" ]]; then continue; fi
    case "$tran" in usb|nvme|sata) ;; *) continue ;; esac
    if lsblk -no MOUNTPOINT "$name" 2>/dev/null | grep -q .; then continue; fi
    lsblk -no UUID "$name"; break
  done | head -1
}

CURRENT_SRC="$(findmnt -no SOURCE "$DATA_ROOT" 2>/dev/null || echo none)"
echo "       ${DATA_ROOT} currently on: $CURRENT_SRC"

# Initialised here because the fstab section below reads them under 'set -u'
# even when no external disk is present.
SSD=""
SSD_DEV=""
SSD_SIZE=0

SSD="$(find_ssd || true)"

if [[ -n "$SSD" ]]; then
  SSD_DEV="$(lsblk -no NAME /dev/disk/by-uuid/"$SSD" 2>/dev/null | head -1)"
  SSD_SIZE="$(lsblk -bdno SIZE /dev/disk/by-uuid/"$SSD" 2>/dev/null || echo 0)"
  ok "External SSD detected: /dev/$SSD_DEV  UUID=$SSD  ($(( SSD_SIZE / 1000000000 )) GB)"
  if [[ "$CURRENT_SRC" == "/dev/$SSD_DEV" ]]; then ok "Already mounted at $DATA_ROOT"; fi
  if [[ -z "$SSD_UUID" ]]; then warn "Auto-detected. Pin it in config/project.env: SSD_UUID=$SSD"; fi
else
  warn "No external SSD found."
  if [[ "$CURRENT_SRC" == "/dev/mmcblk0"* ]]; then
    warn "Data will live on the SD card. Expect slow first-load and SD wear."
    warn "Attach the SSD, then re-run: sudo bash scripts/02-setup-storage.sh --remount"
  fi
fi

# ============================================================ 3. mount / fstab
step "3. Mount point and fstab"
NEEDS_ROOT=0
if [[ "$CURRENT_SRC" != "/dev/$SSD_DEV" && -n "${SSD_DEV:-}" ]]; then NEEDS_ROOT=1; fi
if [[ ! -d "$DATA_ROOT" ]]; then NEEDS_ROOT=1; fi
if (( NEEDS_ROOT )) && [[ $EUID -ne 0 ]]; then
  die "Needs root for the mount point. Re-run: sudo bash $0"
fi

if [[ ! -d "$DATA_ROOT" ]]; then
  mkdir -p "$DATA_ROOT"
  ok "created $DATA_ROOT"
fi

# Mount the SSD device (if any) onto DATA_ROOT.
if [[ -n "${SSD_DEV:-}" ]] && [[ "$CURRENT_SRC" != "/dev/$SSD_DEV" ]]; then
  umount "$DATA_ROOT" 2>/dev/null || true
  mount "/dev/$SSD_DEV" "$DATA_ROOT" && ok "mounted /dev/$SSD_DEV at $DATA_ROOT"
  if ! grep -qE "^UUID=$SSD[[:space:]]+$DATA_ROOT" /etc/fstab; then
    printf '# Annual Day showcase - data volume (added by 02-setup-storage.sh)\nUUID=%s %s ext4 defaults,nofail,noatime 0 2\n' \
      "$SSD" "$DATA_ROOT" >> /etc/fstab
    ok "fstab entry added (survives reboot)"
  else
    ok "fstab entry already present"
  fi
else
  ok "No mount action needed"
fi

# Free space at the final location.
AVAIL_GB="$(df -BG --output=avail "$DATA_ROOT" | tail -1 | tr -dc '0-9')"
echo "       Free at $DATA_ROOT: ${AVAIL_GB} GB"
if (( AVAIL_GB < 10 )); then
  warn "Less than 10 GB free - Docker images need ~7 GB on their own."
fi

# ============================================================ 4. directory tree
step "4. Creating the data tree"
# nextcloud/db is created and owned by the postgres container itself.
DIRS=(
  "nextcloud/html" "nextcloud/config" "nextcloud/data" "nextcloud/custom_apps"
  "nextcloud/redis" "jellyfin/config" "uptime-kuma/data"
  "media/films" "media/series" "media/music" "media/photos"
  "backups"
)
for d in "${DIRS[@]}"; do
  mkdir -p "$DATA_ROOT/$d"
  echo "       $DATA_ROOT/$d"
done

# Nextcloud's data/config dirs must be writable by uid 33 (www-data) inside the
# container. Setting host ownership to 33 is what the official image expects.
chown -R 33:33 "$DATA_ROOT/nextcloud/config" "$DATA_ROOT/nextcloud/data" 2>/dev/null \
  && ok "nextcloud data/config owned by 33:33 (www-data)" \
  || warn "Could not chown nextcloud dirs to 33:33 (the image will fix it on first start)"

chown -R "$PUID:$PGID" "$DATA_ROOT/jellyfin" "$DATA_ROOT/uptime-kuma" "$DATA_ROOT/backups" 2>/dev/null \
  && ok "jellyfin / uptime-kuma / backups owned by $PUID:$PGID" || true

# Media must be READABLE by the Jellyfin container (runs as PUID:PGID) and
# WRITABLE by the operator, otherwise copying a film in - or generating a demo
# clip with ffmpeg - fails with "Permission denied".
chown -R "$TARGET_UID:$TARGET_GID" "$MEDIA_ROOT" 2>/dev/null \
  && ok "media tree owned by $TARGET_USER (so films can be copied in)" \
  || warn "could not chown $MEDIA_ROOT to $TARGET_USER - copy files in with sudo"
find "$MEDIA_ROOT" -type d -exec chmod 755 {} + 2>/dev/null || true
find "$MEDIA_ROOT" -type f -exec chmod 644 {} + 2>/dev/null || true
ok "media tree readable by the Jellyfin container"

# SD-card wear mitigation: many small files are the killer.
if [[ "$(findmnt -no SOURCE "$DATA_ROOT")" == /dev/mmcblk* ]]; then
  warn "Enabling periodic TRIM to reduce SD wear"
  if command -v fstrim >/dev/null && systemctl list-unit-files fstrim.timer >/dev/null 2>&1; then
    systemctl enable --now fstrim.timer 2>/dev/null && ok "fstrim.timer enabled" || warn "fstrim.timer not enabled"
  fi
fi

# ================================================================ 5. summary
echo
echo "${B}==============================================================${N}"
echo "${G}Storage ready.${N}  DATA_ROOT=$DATA_ROOT  (free: ${AVAIL_GB} GB)"
echo "${B}==============================================================${N}"
echo
echo "Next: bash scripts/03-wifi-hotspot.sh   # visitor Wi-Fi"
echo "      bash scripts/04-deploy.sh          # start the stack"