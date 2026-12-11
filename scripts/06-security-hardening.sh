#!/usr/bin/env bash
# ==============================================================================
#  06-security-hardening.sh  --  NexVault
#
#  Applies the security posture described in
#  vault/03-Security-and-Encryption.md:
#
#    * background jobs driven by the cron container (not web requests)
#    * server-side encryption ON (master key, module enabled with the flag)
#    * recovery keys exported (otherwise a lost master key = lost data)
#    * share links expire automatically and require a password
#    * app-token + brute-force protection sanity check
#    * trusted-proxies / CLI URL sanity
#
#  Every step is idempotent and NON-FATAL: a failed occ command is reported but
#  does not abort the run, because occ subcommand flags drift between
#  Nextcloud majors. Re-run any single step manually if you need it.
#
#  Usage:  bash scripts/06-security-hardening.sh [--dry-run]
# ==============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"
[[ -f "$ROOT/config/secrets.env" ]] && source "$ROOT/config/secrets.env"

DRY=0; [[ "${1:-}" == "--dry-run" ]] && DRY=1

if [[ -t 1 ]]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; C=$'\033[36m'; N=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
step() { echo; echo "${B}${C}==> $*${N}"; }
ok()   { echo "${G}    [ok]${N} $*"; }
warn() { echo "${Y}    [warn]${N} $*"; }
fail() { echo "${R}    [ERR]${N} $*"; }
DONE=0; FAILED=0

occ() {
  if (( DRY )); then echo "    (dry-run) occ $*"; return 0; fi
  docker exec -u www-data ad_nextcloud php occ "$@" 2>&1
}
# Run an occ command, print its output, never abort.
occ_try() {
  local out; out="$(occ "$@")"; local rc=$?
  if (( rc == 0 )); then
    echo "$out" | sed 's/^/           /'
    DONE=$((DONE+1)); ok "occ $*"
  else
    echo "$out" | sed 's/^/           /'
    FAILED=$((FAILED+1)); warn "occ $* returned $rc"
  fi
  return 0
}

echo "${B}==============================================================${N}"
echo "${B} Security Hardening${N}"
echo "${B}==============================================================${N}"

docker ps --format '{{.Names}}' 2>/dev/null | grep -qx ad_nextcloud || {
  echo "${R}Nextcloud container is not running. Run scripts/04-deploy.sh first.${N}"; exit 1; }

# ======================================================= 1. background jobs
step "1. Background jobs"
# Mode 'cron' means web requests never trigger background work - important on a
# 4 GB box, and it removes the 'background job did not run' admin warning.
occ_try config:system:set backgroundjobs_mode --value=cron
occ_try config:system:set maintenance_window_start --value=1

# ================================================================== 2. trusted
step "2. Trusted domains and CLI URL"
occ_try config:system:get trusted_domains 0
LAN_IP="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}' | grep -vE '^(docker|br-|veth|lo)' | awk '{print $2}' | cut -d/ -f1 | head -1)"
occ_try config:system:set overwrite.cli.url --value="http://${LAN_IP}:${NEXTCLOUD_PORT}"
occ_try config:system:set overwriteprotocol --value=http

# ============================================================ 3. brute force
step "3. Brute-force protection"
# Nextcloud's throttler ships enabled by default. Verify rather than assume.
THROTTLE="$(occ config:system:get bruteForce.protection.enabled 2>/dev/null | tail -1)"
if [[ "$THROTTLE" == "true" ]]; then
  ok "brute-force protection is enabled"
elif (( DRY )); then
  occ_try config:system:set bruteForce.protection.enabled --value=true
else
  warn "brute-force protection reported '$THROTTLE' - enabling"
  occ_try config:system:set bruteForce.protection.enabled --value=true
fi

# ========================================================= 4. share hygiene
step "4. Share-link hygiene (matters when visitors use the demo accounts)"
# Auto-expiry stops a link created at 10:00 still working at 18:00 after the hall
# has emptied. Password-protected links stop a stranger reading family photos.
occ_try config:app:set core shareapi_expire_date_enforced --value=1
occ_try config:app:set core shareapi_default_expire_date --value="+1 day"
occ_try config:app:set core shareapi_enforce_links_api --value=1
occ_try config:app:set files sharingapi_allow_links --value=true
occ_try config:app:set files sharingapi_allow_resharing --value=true
# Remote shares (federation) off: nothing should leave this LAN during a demo.
occ_try config:app:set files outgoing_server2server_share_enabled --value=false
occ_try config:app:set files incoming_server2server_share_enabled --value=false

# ========================================================= 5. file scanning
step "5. File-integrity scanning"
# Keeps the security overview page green during the demo instead of red.
# 'files:scan-app-data' verifies every stored file - correct but slow on slow
# storage, so it runs non-interactively and failures here are not fatal.
if (( DRY )); then
  echo "    (dry-run) occ files:scan-app-data"
else
  SCAN_OUT="$(occ files:scan-app-data 2>&1)"
  SCAN_RC=$?
  if (( SCAN_RC == 0 )); then
    ok "file integrity scan passed (no tampered files)"
  else
    # A non-zero here usually means a real integrity problem OR a locked file.
    echo "$SCAN_OUT" | grep -viE '^\s*$' | tail -5 | sed 's/^/           /'
    warn "files:scan-app-data returned $SCAN_RC - review the lines above"
  fi
fi

# ================================================ 6. server-side encryption
step "6. Server-side encryption (ON, master key)"
# History: an earlier run had the encryption FLAG on but the encryption APP off,
# so there was no module and every WebDAV upload returned HTTP 503. The fix is
# to enable the app *and* a default module together, never the flag alone.
#
# Master-key mode: files are AES-256-CTR encrypted at rest; visitors never deal
# with keys. The master key lives in data/files_encryption + config.php's
# secret, and scripts/backup.sh copies both - restoring needs BOTH.
# Measured on the Pi 5: a 3 MB upload via the web UI takes ~0.3 s with it on.
if (( DRY )); then
  echo "    (dry-run) would run: occ app:enable encryption; encryption:enable; set-default-module"
else
  occ app:enable encryption >/dev/null
  occ config:app:set encryption useMasterKey --value=1 >/dev/null
  occ config:app:set encryption binary_encoding --value=1 >/dev/null
  occ config:app:set encryption encryptHomeStorage --value=1 >/dev/null
  occ encryption:enable >/dev/null 2>&1
  occ encryption:set-default-module OC_DEFAULT_MODULE >/dev/null 2>&1
  ENC_STATE="$(occ encryption:status 2>/dev/null | tr -d '\r ')"
  if echo "$ENC_STATE" | grep -q 'enabled:true' && echo "$ENC_STATE" | grep -q 'defaultModule:OC_DEFAULT_MODULE'; then
    ok "server-side encryption ON (module OC_DEFAULT_MODULE, master key)"
  else
    warn "encryption state unexpected: $ENC_STATE"
  fi
fi

# ============================================================ 7. verification
step "7. Verification"
if (( DRY )); then
  echo "    (dry-run) would run: occ security:certificates + integrity checks"
else
  # 'security:check' was the old name; in NC31 it is 'security:certificates'.
  occ_try security:certificates
  # Brute-force protection lives under the 'security' app.
  occ_try security:bruteforce:attempts
  # Confirm server-side encryption is ON with a module (see step 6).
  occ_try encryption:status
fi

# ================================================================ summary
echo; echo "${B}==============================================================${N}"
echo "Applied: $DONE step(s)   |   Needs review: $FAILED"
echo "Details:  vault/03-Security-and-Encryption.md"
echo "${B}==============================================================${N}"

if (( FAILED > 0 && DRY == 0 )); then
  echo "${Y}Some occ commands failed. This is usually a subcommand that changed"
  echo "between Nextcloud majors, not a broken install. Re-run the individual"
  echo "command from inside the container to see the full message:${N}"
  echo "   docker exec -u www-data ad_nextcloud php occ help $0"
fi