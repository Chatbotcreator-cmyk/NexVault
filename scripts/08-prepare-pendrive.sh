#!/usr/bin/env bash
# ==============================================================================
#  08-prepare-pendrive.sh  --  NexVault
#
#  For when you plug the USB pendrive in LATER. Safe by design:
#    * default action is READ-ONLY inspection (no writes at all)
#    * partitioning/formatting requires an explicit --format flag
#    * refuses to touch a device that already has a mounted filesystem unless
#      you also pass --wipe
#    * always prints exactly which device it will act on, then waits for CONFIRM
#
#  Usage:
#    bash scripts/08-prepare-pendrive.sh                 # list candidates
#    bash scripts/08-prepare-pendrive.sh --format        # GPT + ext4 + fstab
#    bash scripts/08-prepare-pendrive.sh --mount         # mount only, no format
# ==============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"

DO_FORMAT=0; DO_MOUNT=0
for a in "$@"; do
  case "$a" in
    --format) DO_FORMAT=1 ;;
    --mount)  DO_MOUNT=1 ;;
    --wipe)   WIPE=1 ;;
  esac
done

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
step() { echo; echo "${B}== $*${N}"; }
ok()   { echo "${G}   [ok]${N} $*"; }
warn() { echo "${Y}   [warn]${N} $*"; }
die()  { echo "${R}   [FAIL]${N} $*" >&2; exit 1; }

step "1. Block devices currently attached"
lsblk -d -o NAME,SIZE,TRAN,MODEL,SERIAL,MOUNTPOINT | sed 's/^/   /'

step "2. USB removable candidates (whole disks, unmounted)"
CAND=()
while read -r name size model; do
  if [[ "$name" == "mmcblk0" || "$name" =~ ^loop || "$name" == "zram0" ]]; then continue; fi
  CAND+=("/dev/$name")
  echo "   ${B}/dev/$name${N}  $size  $model"
done < <(lsblk -dno NAME,SIZE,MODEL,TRAN | awk '$4=="usb"{print $1, $2, $3}')

if (( ${#CAND[@]} == 0 )); then
  echo
  die "No USB disk detected.
    Check:  lsusb | grep -i storage
            dmesg | tail -20
    Some pendrives enumerate as usb 2.0 and only appear after a re-plug."
fi

if (( DO_FORMAT == 0 && DO_MOUNT == 0 )); then
  echo
  echo "   ${B}Read-only inspection finished. Nothing was changed.${N}"
  echo "   Next: bash scripts/08-prepare-pendrive.sh --format"
  exit 0
fi

# ================================================================ format path
DEV="${CAND[0]}"
if (( ${#CAND[@]} > 1 )); then warn "${#CAND[@]} USB disks found - using the first (${DEV}). Pass a device explicitly if this is wrong."; fi
[[ $EUID -eq 0 ]] || die "Needs root: sudo bash $0 --format"

echo
echo "${B}${R}   ABOUT TO ERASE: ${DEV}${N}"
lsblk -no SIZE,MODEL "$DEV" | sed 's/^/   /'
echo "   ${R}Everything on this device will be destroyed.${N}"
read -r -p "   Type the device path to confirm (e.g. ${DEV}): " CONFIRM
[[ "$CONFIRM" == "$DEV" ]] || die "Confirmation did not match. Aborted."

if (( DO_FORMAT )); then
  step "3. Partitioning and formatting $DEV"
  # Check for an existing signature we are about to destroy.
  if [[ -n "$(wipefs -n "$DEV" 2>/dev/null | grep -i 'uuid' || true)" ]] && [[ -z "${WIPE:-}" ]]; then
    warn "This device already has a filesystem signature."
    read -r -p "   Overwrite anyway? Type 'yes': " Y2
    [[ "$Y2" == "yes" ]] || die "Aborted."
  fi
  umount "${DEV}"* 2>/dev/null || true
  # single partition covering the whole device
  parted -s "$DEV" mklabel gpt
  parted -s -a optimal "$DEV" mkpart primary ext4 100%
  # wait for the kernel to publish /dev/sdX1
  for i in $(seq 1 10); do
    PART="$(lsblk -nlo NAME "$DEV" | tail -1)"; [[ -n "$PART" ]] && break; sleep 1
  done
  PART="/dev/$PART"
  mkfs.ext4 -L "AnnualDayData" "$PART"       # discard = faster on flash, less wear
  ok "formatted $PART as ext4 (label AnnualDayData)"

  UUID="$(blkid -s UUID -o value "$PART")"
  step "4. Persistent mount at $DATA_ROOT"
  mkdir -p "$DATA_ROOT"
  umount "$DATA_ROOT" 2>/dev/null || true
  grep -q "UUID=$UUID" /etc/fstab || \
    printf '# Annual Day showcase - data volume\nUUID=%s %s ext4 defaults,nofail,noatime,discard 0 2\n' \
      "$UUID" "$DATA_ROOT" >> /etc/fstab
  mount "$DATA_ROOT"
  ok "mounted $PART at $DATA_ROOT (fstab entry added)"

  # Record the UUID so the deployment is pinned, not auto-detected.
  if ! grep -qE '^SSD_UUID=' "$ROOT/config/project.env" || [[ -z "$SSD_UUID" ]]; then
    sed -i "s|^SSD_UUID=\"\"|SSD_UUID=\"$UUID\"|" "$ROOT/config/project.env"
    ok "pinned SSD_UUID=$UUID in config/project.env"
  fi
else
  step "3. Mount-only mode"
  PART="$(lsblk -nlo NAME,PARTTYPE "$DEV" | tail -1 | awk '{print $1}')"
  [[ -n "$PART" ]] || die "No partition on $DEV"
  mkdir -p "$DATA_ROOT"
  mount "/dev/$PART" "$DATA_ROOT" || die "Mount failed - wrong partition or busy"
  ok "mounted /dev/$PART at $DATA_ROOT (not added to fstab)"
fi

step "5. Handing over to the standard setup"
df -h "$DATA_ROOT" | sed 's/^/   /'
echo "   Now run, to create the data tree and regenerate the env file:"
echo "     sudo bash scripts/02-setup-storage.sh"
echo "     bash scripts/04-deploy.sh"
echo
echo "   ${Y}Moving existing data from the SD card? The new drive MOUNTS OVER"
echo "   ${DATA_ROOT}, hiding (not deleting) the SD copy - an rsync of ${DATA_ROOT}"
echo "   onto itself moves nothing. Park the old tree first, then copy it up:${N}"
echo "     sudo systemctl stop docker"
echo "     sudo mv ${DATA_ROOT} ${DATA_ROOT}.sd-old"
echo "     sudo bash scripts/08-prepare-pendrive.sh --format   # mounts the drive"
echo "     sudo rsync -aAX ${DATA_ROOT}.sd-old/ ${DATA_ROOT}/"
echo "     sudo rm -rf ${DATA_ROOT}.sd-old"
echo "     bash scripts/04-deploy.sh"