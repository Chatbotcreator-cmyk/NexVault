#!/usr/bin/env bash
# ==============================================================================
#  backup.sh  --  NexVault
#
#  Backs up the things that cannot be regenerated:
#    * Nextcloud database  (pg_dump -> plain SQL)
#    * Nextcloud user data (files, encrypted, via rsync)
#    * Nextcloud config   (encryption keys live here)
#    * Jellyfin config    (library metadata, watch state, users)
#    * Uptime Kuma data
#    * encryption recovery keys  (copied to a SEPARATE destination if set)
#
#  Schedule it (systemd timer; survives reboots and missed windows):
#    sudo bash scripts/backup.sh --install
#
#  Usage:
#    bash scripts/backup.sh              # back up + prune to 14 days
#    bash scripts/backup.sh --keep 30    # keep 30 days
#    bash scripts/backup.sh --no-prune
#    bash scripts/backup.sh --verify     # check the newest backup is sane
#    bash scripts/backup.sh --status     # is it scheduled? when did it last run?
#    sudo bash scripts/backup.sh --install     # nightly 02:30 systemd timer
#    sudo bash scripts/backup.sh --uninstall
# ==============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"

KEEP_DAYS=14; PRUNE=1; VERIFY_ONLY=0; INSTALL=0; UNINSTALL=0; STATUS=0
for a in "$@"; do
  case "$a" in
    --keep)     KEEP_DAYS="${2:-14}"; shift 2 ;;
    --keep=*)   KEEP_DAYS="${a#*=}"; shift ;;
    --no-prune) PRUNE=0 ;;
    --verify)   VERIFY_ONLY=1 ;;
    --install)  INSTALL=1 ;;
    --uninstall) UNINSTALL=1 ;;
    --status)   STATUS=1 ;;
  esac
done

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
step() { echo; echo "${B}== $*${N}"; }
ok()   { echo "${G}   [ok]${N} $*"; }
warn() { echo "${Y}   [warn]${N} $*"; }
die()  { echo "${R}   [FAIL]${N} $*" >&2; exit 1; }

BACKUP_ROOT="${BACKUP_ROOT:-$DATA_ROOT/backups}"
latest_backup() { ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort | tail -1 || true; }

# --------------------------------------------------------- schedule (systemd)
# The nightly run is a systemd timer rather than a cron entry for one reason
# that matters on a demo Pi: Persistent=true. If the box is powered off at
# 02:30, the backup still runs shortly after the next boot, so a machine that is
# only switched on for the event is never left unprotected by a missed window.
UNIT_SERVICE=/etc/systemd/system/annualday-backup.service
UNIT_TIMER=/etc/systemd/system/annualday-backup.timer

schedule_install() {
  [[ "$(id -u)" -eq 0 ]] || die "run with sudo: sudo bash scripts/backup.sh --install"
  step "Installing the nightly backup timer"
  {
    echo "[Unit]"
    echo "Description=NexVault - nightly backup"
    echo "After=docker.service network-online.target"
    echo "Wants=network-online.target"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "WorkingDirectory=$ROOT"
    echo "Nice=10"
    echo "IOSchedulingClass=idle"
    echo "ExecStart=/usr/bin/env bash $ROOT/scripts/backup.sh"
  } > "$UNIT_SERVICE"
  {
    echo "[Unit]"
    echo "Description=Run the Annual Day backup nightly"
    echo
    echo "[Timer]"
    echo "OnCalendar=*-*-* 02:30:00"
    echo "Persistent=true"
    echo "RandomizedDelaySec=300"
    echo
    echo "[Install]"
    echo "WantedBy=timers.target"
  } > "$UNIT_TIMER"
  systemctl daemon-reload
  systemctl enable --now annualday-backup.timer >/dev/null 2>&1 \
    || die "could not enable the timer"
  ok "annualday-backup.timer enabled (02:30 nightly, Persistent=true)"
  ok "backup runs as root (it must read Nextcloud data owned by www-data)"
  echo
  echo "   Check:   bash scripts/backup.sh --status"
  echo "   Run now: bash scripts/backup.sh"
}

schedule_uninstall() {
  [[ "$(id -u)" -eq 0 ]] || die "run with sudo: sudo bash scripts/backup.sh --uninstall"
  step "Removing the nightly backup timer"
  systemctl disable --now annualday-backup.timer >/dev/null 2>&1 || true
  rm -f "$UNIT_SERVICE" "$UNIT_TIMER"
  systemctl daemon-reload
  ok "timer and service removed (existing backups are kept)"
}

schedule_status() {
  step "Backup schedule"
  if [[ -f "$UNIT_TIMER" ]]; then
    ok "timer installed"
    systemctl list-timers annualday-backup.timer --no-pager 2>/dev/null | sed 's/^/   /'
    echo "   enabled: $(systemctl is-enabled annualday-backup.timer 2>/dev/null || echo unknown)"
  else
    warn "no timer installed - schedule it with: sudo bash scripts/backup.sh --install"
  fi
  step "Existing backups in $BACKUP_ROOT"
  local n; n="$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)"
  if [[ "$n" -eq 0 ]]; then
    warn "none yet"
  else
    ok "$n backup(s), $(du -sh "$BACKUP_ROOT" 2>/dev/null | cut -f1) total"
    local l; l="$(latest_backup)"
    if [[ -n "$l" ]]; then
      echo "   newest: $l  ($(du -sh "$l" 2>/dev/null | cut -f1 || echo '?'), $(( ( $(date +%s) - $(stat -c %Y "$l") ) / 86400 )) day(s) old)"
    fi
  fi
}

if (( INSTALL ));   then schedule_install;   exit 0; fi
if (( UNINSTALL )); then schedule_uninstall; exit 0; fi
if (( STATUS ));    then schedule_status;    exit 0; fi

command -v rsync >/dev/null || die "rsync missing (sudo apt-get install -y rsync)"

STAMP="$(date +%Y%m%d-%H%M%S)"
DEST="$BACKUP_ROOT/$STAMP"

# ------------------------------------------------------------------- verify
if (( VERIFY_ONLY )); then
  step "Verifying the most recent backup"
  L="$(latest_backup)"
  [[ -d "$L" ]] || die "No backups in $BACKUP_ROOT"
  echo "   newest: $L"
  size="$(du -sh "$L" 2>/dev/null | cut -f1 || true)"
  echo "   size  : ${size:-unknown - run this check with sudo (data is owned by www-data)}"
  echo "   age   : $(( ( $(date +%s) - $(stat -c %Y "$L") ) / 86400 )) day(s)"
  RC=0
  for req in db.sql nextcloud/config nextcloud/data jellyfin/config uptime-kuma/data secrets; do
    if [[ -e "$L/$req" ]]; then ok "$req present"
    else warn "$req MISSING from this backup"; RC=1; fi
  done
  # A pg_dump that is 0 bytes is the classic silent failure.
  if [[ -f "$L/db.sql" ]]; then
    if head -c 200 "$L/db.sql" | grep -qi 'postgresql database dump'; then
      ok "db.sql looks like a valid pg_dump"
    else
      warn "db.sql does not look like a pg_dump header"; RC=1
    fi
  fi
  (( RC == 0 )) && ok "backup looks usable" || warn "restore rehearsal is recommended"
  exit $RC
fi

# ------------------------------------------------------------ root for the data
# nextcloud/data is 0770 www-data and nextcloud/config/config.php is 0640
# www-data. A non-root run rsyncs "permission denied" for exactly the two
# directories that matter most, then reports success. Refuse to pretend.
if [[ "$(id -u)" -ne 0 ]]; then
  if [[ ! -r "$DATA_ROOT/nextcloud/data" || ! -r "$DATA_ROOT/nextcloud/config/config.php" ]]; then
    die "cannot read the Nextcloud data as $(id -un). Run: sudo bash scripts/backup.sh"
  fi
fi

# ------------------------------------------------------------------- backup
step "1. Preparing $DEST"
mkdir -p "$DEST"
ok "$DEST"

step "2. Nextcloud database"
if docker ps --format '{{.Names}}' | grep -qx ad_db; then
  # Plain SQL, not a tar of the data dir: version-proof and human-inspectable.
  # The credentials live in config/project.env (NEXTCLOUD_DB_USER/NAME), NOT in
  # secrets.env - reading the wrong file left -U empty and pg_dump tried to
  # connect as the exec user "root", failing with 'role "root" does not exist'.
  if docker exec ad_db pg_dump -U "$NEXTCLOUD_DB_USER" -d "$NEXTCLOUD_DB_NAME" \
       --clean --if-exists > "$DEST/db.sql" 2>"$DEST/pgdump.err"; then
    chmod 600 "$DEST/db.sql"
    rm -f "$DEST/pgdump.err"
    ok "db.sql ($(du -h "$DEST/db.sql" | cut -f1))"
  else
    warn "pg_dump failed: $(tail -2 "$DEST/pgdump.err" 2>/dev/null)"
    rm -f "$DEST/db.sql" "$DEST/pgdump.err"
  fi
else
  warn "ad_db not running - skipping database"
fi

step "3. Nextcloud data and config"
# Encryption keys live in nextcloud/config. Losing that dir = losing the files.
for d in nextcloud/config nextcloud/data; do
  src="$DATA_ROOT/$d"
  [[ -d "$src" ]] || { warn "$src missing"; continue; }
  mkdir -p "$DEST/$d"
  # -a archive, -H keep hardlinks, --numeric-ids keep uid/gid.
  # --exclude keeps caches and thumbnails, which regenerate from scratch.
  if rsync -aH --delete \
      --exclude='.cache/' --exclude='files_trashbin/' \
      --exclude='*.log' --exclude='index.html' --exclude='oc_filecache/' \
      "$src/" "$DEST/$d/"; then
    ok "$(printf '%-22s %s' "$d" "$(du -sh "$DEST/$d" | cut -f1)")"
  else
    warn "rsync failed for $d"
  fi
done

step "4. Jellyfin and Uptime Kuma configuration"
for d in jellyfin/config uptime-kuma/data; do
  src="$DATA_ROOT/$d"
  [[ -d "$src" ]] || continue
  mkdir -p "$DEST/$d"
  rsync -aH --delete --exclude='Cache/' --exclude='*.log' "$src/" "$DEST/$d/" 2>/dev/null \
    && ok "$(printf '%-22s %s' "$d" "$(du -sh "$DEST/$d" | cut -f1)")" \
    || warn "rsync failed for $d"
done
# The media library itself is excluded on purpose - it is the largest thing
# here and the least irreplaceable. Back up films separately, or accept losing
# them to a drive failure.

step "5. Secrets and encryption recovery keys"
for f in "$DATA_ROOT/.master-key" "$DATA_ROOT/.recovery-keys" "$ROOT/config/secrets.env"; do
  [[ -f "$f" ]] || continue
  mkdir -p "$DEST/secrets"
  cp -p "$f" "$DEST/secrets/$(basename "$f")"
  chmod 600 "$DEST/secrets/$(basename "$f")"
  ok "copied $(basename "$f")"
done
# The whole point of a backup is that it exists somewhere else.
if [[ -n "${OFFSITE_DEST:-}" ]]; then
  step "6. Copying off-site"
  # shellcheck disable=SC2086
  if rsync -aH --delete "$DEST/" "$OFFSITE_DEST/$STAMP/"; then
    ok "copied to $OFFSITE_DEST/$STAMP"
    [[ -f "$DEST/secrets/.recovery-keys" ]] && \
      cp -p "$DEST/secrets/.recovery-keys" "$OFFSITE_DEST/.recovery-keys" && \
      ok "recovery keys copied to $OFFSITE_DEST (separate location, on purpose)"
  else
    warn "off-site copy failed - is the external drive mounted?"
  fi
else
  echo
  echo "   ${Y}Note: OFFSITE_DEST is unset, so this backup is on the same machine"
  echo "   as the data. It protects against accidental deletion, not against"
  echo "   losing the drive. Set OFFSITE_DEST=/mnt/other-disk/backups once a"
  echo "   second drive exists.${N}"
fi

step "7. Manifest"
{
  echo "backup_stamp : $STAMP"
  echo "data_root    : $DATA_ROOT"
  echo "created_by   : $HOSTNAME"
  echo "nextcloud    : $(docker exec -u www-data ad_nextcloud php occ status 2>/dev/null | grep -E 'version' | head -1 | sed 's/^[[:space:]]*-[[:space:]]*//')"
  echo "total_size   : $(du -sh "$DEST" | cut -f1)"
} > "$DEST/MANIFEST.txt"
ok "MANIFEST.txt written"

# -------------------------------------------------------------------- prune
if (( PRUNE )); then
  step "8. Pruning backups older than $KEEP_DAYS days"
  REMOVED=0
  while read -r old; do
    [[ -d "$old" ]] || continue
    echo "   removing $old"
    rm -rf "$old"; REMOVED=$((REMOVED+1))
  done < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime "+$KEEP_DAYS" 2>/dev/null)
  ok "removed $REMOVED old backup(s)"
fi

echo
echo "${B}==============================================================${N}"
echo "${G}Backup complete${N}  ->  $DEST  ($(du -sh "$DEST" | cut -f1))"
echo "${B}==============================================================${N}"
echo "   Restore instructions: vault/03-Security-and-Encryption.md#backups"
echo "   Verify later:        bash scripts/backup.sh --verify"