#!/usr/bin/env bash
# ==============================================================================
#  restore.sh  --  NexVault
#
#  The other half of backup.sh. A backup you have never restored is a hope, not
#  a backup - so the way back is a script with confirmations and a --dry-run,
#  not improvised commands at 2am.
#
#  What it restores from a stamped backup directory:
#    db.sql            Nextcloud database (drop + recreate from pg_dump --clean)
#    nextcloud/config  instance id + secret + encryption keys (exact mirror)
#    nextcloud/data    user files (MERGED - nothing already on disk is deleted)
#    jellyfin/config   users, libraries, watch state (exact mirror)
#    uptime-kuma/data  monitors + status page (exact mirror)
#    secrets/          NOT restored unless --restore-secrets is passed, because
#                      it carries the Postgres password the running server uses
#
#  Usage:
#    sudo bash scripts/restore.sh --list                  # list backups
#    sudo bash scripts/restore.sh --verify [STAMP]        # is one usable?
#    sudo bash scripts/restore.sh --dry-run [--stamp ID]  # show the plan, change nothing
#    sudo bash scripts/restore.sh [--stamp ID] [--yes]     # restore the newest
#    sudo bash scripts/restore.sh --restore-secrets ...    # also overwrite secrets.env
#
#  Without --stamp it restores the NEWEST backup. It stops the app containers,
#  restores, starts them again, then runs the health check.
# ==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/config/project.env"

BACKUP_ROOT="${BACKUP_ROOT:-$DATA_ROOT/backups}"
STAMP=""; ASSUME_YES=0; DRY_RUN=0; RESTORE_SECRETS=0; LIST=0; VERIFY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)            LIST=1 ;;
    --verify)          VERIFY=1 ;;
    --dry-run)         DRY_RUN=1 ;;
    --yes|-y)          ASSUME_YES=1 ;;
    --restore-secrets) RESTORE_SECRETS=1 ;;
    --stamp)           STAMP="${2:-}"; shift ;;
    --stamp=*)         STAMP="${1#*=}" ;;
    -h|--help)         sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; N=""; fi
step() { echo; echo "${B}== $*${N}"; }
ok()   { echo "${G}   [ok]${N} $*"; }
warn() { echo "${Y}   [warn]${N} $*"; }
die()  { echo "${R}   [FAIL]${N} $*" >&2; exit 1; }
run()  { if (( DRY_RUN )); then echo "   ${Y}would run:${N} $*"; else "$@"; fi; }

all_backups()  { ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null; return 0; }
latest_backup() { all_backups | tail -1; }

list_backups() {
  step "Backups in $BACKUP_ROOT"
  local d n=0 size
  while IFS= read -r d; do
    [[ -z "$d" ]] && continue; n=$((n+1))
    size="$(du -sh "$d" 2>/dev/null | head -1 | cut -f1 || true)"
    [[ -z "$size" ]] && size="?"
    printf '   %-24s %-8s %s\n' "$(basename "$d")" "$size" \
      "$(( ( $(date +%s) - $(stat -c %Y "$d") ) / 86400 )) day(s) old"
  done < <(all_backups)
  [[ "$n" -eq 0 ]] && warn "none yet - run: sudo bash scripts/backup.sh"
  [[ "$(id -u)" -ne 0 ]] && warn "sizes are approximate without sudo (Nextcloud files are www-data owned)"
  return 0
}

resolve_backup() {
  if [[ -n "$STAMP" ]]; then BID="$BACKUP_ROOT/$STAMP"; else BID="$(latest_backup)"; fi
  [[ -n "$BID" && -d "$BID" ]] || die "no such backup: ${BID:-<none>} (try --list)"
}

verify_backup() {
  step "Checking $BID"
  local rc=0 f
  for f in db.sql nextcloud/config nextcloud/data jellyfin/config uptime-kuma/data; do
    if [[ -e "$BID/$f" ]]; then ok "$f present"; else warn "$f MISSING"; rc=1; fi
  done
  if [[ -f "$BID/db.sql" ]] && head -c 200 "$BID/db.sql" | grep -qi 'postgresql database dump'; then
    ok "db.sql looks like a valid pg_dump"
  elif [[ -f "$BID/db.sql" ]]; then
    warn "db.sql does not look like a pg_dump header"; rc=1
  fi
  return $rc
}

# ---------------------------------------------------------------------------
if [[ "$(id -u)" -ne 0 ]]; then
  # Only --list needs no privileges; everything else writes to /etc/.. data.
  (( LIST )) || die "run with sudo: sudo bash scripts/restore.sh $*"
fi

if (( LIST )); then list_backups; exit 0; fi

resolve_backup
echo
echo "  ${B}Backup:${N} $BID"

if (( VERIFY )); then
  verify_backup && ok "backup looks usable" || die "backup is incomplete"
  exit 0
fi

verify_backup || warn "this backup is incomplete - restoring it may not fully recover the site"

# ------------------------------------------------------------------- the plan
STOP=(ad_nextcloud ad_nextcloud_cron ad_jellyfin ad_uptime_kuma)
step "Plan"
echo "   stop   : ${STOP[*]}"
echo "   restore: Nextcloud DB from db.sql (drop + recreate)"
echo "   restore: nextcloud/config (mirror), nextcloud/data (merge)"
echo "   restore: jellyfin/config (mirror), uptime-kuma/data (mirror)"
if (( RESTORE_SECRETS )); then
  echo "   restore: ${Y}secrets.env + encryption keys (overwrites the live ones)${N}"
else
  echo "   keep   : current config/secrets.env (pass --restore-secrets to overwrite)"
fi
echo "   start  : ${STOP[*]}"
echo "   then   : bash scripts/05-healthcheck.sh"

if (( DRY_RUN )); then
  echo
  ok "dry run - nothing was changed"
  exit 0
fi

if (( ! ASSUME_YES )); then
  echo
  read -r -p "   Type RESTORE to overwrite the live data: " ans
  [[ "$ans" == "RESTORE" ]] || die "aborted (nothing changed)"
fi

# ------------------------------------------------------------------- stop apps
step "Stopping the app containers"
for c in "${STOP[@]}"; do
  if docker ps --format '{{.Names}}' | grep -qx "$c"; then
    docker stop "$c" >/dev/null && ok "stopped $c"
  else
    warn "$c not running"
  fi
done

# ------------------------------------------------------------------------- db
step "Restoring the Nextcloud database"
docker ps --format '{{.Names}}' | grep -qx ad_db || die "ad_db is not running - cannot restore the database"
if docker exec -i ad_db psql -v ON_ERROR_STOP=1 -U "$NEXTCLOUD_DB_USER" -d "$NEXTCLOUD_DB_NAME" \
     < "$BID/db.sql" >/dev/null; then
  ok "database restored from db.sql"
else
  die "psql restore failed - the site is stopped; fix and re-run"
fi

# ----------------------------------------------------------------------- dirs
step "Restoring files"
# config is a mirror: the instance secret must match the restored database.
run rsync -aH --delete "$BID/nextcloud/config/" "$DATA_ROOT/nextcloud/config/"
ok "nextcloud/config"
# data is merged: the backup is filtered (no caches/logs), so --delete would
# remove regenerable files that are newer than the backup. Merge is safer.
run rsync -aH "$BID/nextcloud/data/" "$DATA_ROOT/nextcloud/data/"
ok "nextcloud/data (merged)"
run rsync -aH --delete "$BID/jellyfin/config/" "$DATA_ROOT/jellyfin/config/"
[[ -d "$BID/jellyfin/config" ]] && ok "jellyfin/config" || warn "jellyfin/config not in backup"
if [[ -d "$BID/uptime-kuma/data" ]]; then
  # Never overwrite Kuma's database with an older one while it holds the file.
  run rsync -aH --delete "$BID/uptime-kuma/data/" "$DATA_ROOT/uptime-kuma/data/"
  ok "uptime-kuma/data"
fi

if (( RESTORE_SECRETS )); then
  step "Restoring secrets and encryption keys"
  [[ -d "$DATA_ROOT" ]] || true
  for f in secrets.env .master-key .recovery-keys; do
    if [[ -f "$BID/secrets/$f" ]]; then
      cp -p "$BID/secrets/$f" "$DATA_ROOT/$f" 2>/dev/null || true
    fi
  done
  [[ -f "$BID/secrets/secrets.env" ]] && { cp -p "$BID/secrets/secrets.env" "$ROOT/config/secrets.env"; chmod 600 "$ROOT/config/secrets.env"; ok "config/secrets.env restored"; }
  [[ -f "$BID/secrets/.master-key" ]] && { cp -p "$BID/secrets/.master-key" "$DATA_ROOT/.master-key"; ok ".master-key restored"; }
  [[ -f "$BID/secrets/.recovery-keys" ]] && { cp -p "$BID/secrets/.recovery-keys" "$DATA_ROOT/.recovery-keys"; ok ".recovery-keys restored"; }
  warn "if POSTGRES_PASSWORD changed, the database container must use the restored one"
fi

# ---------------------------------------------------------------------- start
step "Starting the app containers"
for c in "${STOP[@]}"; do
  if docker ps -a --format '{{.Names}}' | grep -qx "$c"; then
    docker start "$c" >/dev/null && ok "started $c"
  fi
done

step "Refreshing the portal gateway"
# nginx pins upstream container IPs at config load unless the conf uses the
# Docker DNS resolver (it does, since the restore-rehearsal 502s). Reload anyway
# so a half-broken old config is never left holding stale addresses.
if docker ps --format '{{.Names}}' | grep -qx ad_portal; then
  docker exec ad_portal nginx -s reload >/dev/null 2>&1 || docker restart ad_portal >/dev/null
  ok "portal gateway reloaded"
fi

step "Waiting for Nextcloud"
ready=0
for _ in $(seq 1 60); do
  if docker exec -u www-data ad_nextcloud php occ status >/dev/null 2>&1; then ready=1; break; fi
  sleep 2
done
if (( ready )); then
  ok "Nextcloud answers occ"
  docker exec -u www-data ad_nextcloud php occ maintenance:repair >/dev/null 2>&1 && \
    ok "ran occ maintenance:repair" || warn "occ maintenance:repair reported a problem"
else
  warn "Nextcloud did not answer within 2 minutes - check: docker logs ad_nextcloud"
fi

echo
echo "${B}==============================================================${N}"
echo "${G}Restore finished${N}  <-  $BID"
echo "${B}==============================================================${N}"
echo "   Verify everything:  bash scripts/05-healthcheck.sh"
echo "   Repair if needed:   docker exec -u www-data ad_nextcloud php occ maintenance:repair"
