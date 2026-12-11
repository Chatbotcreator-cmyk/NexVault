#!/usr/bin/env bash
# ==============================================================================
#  12-uptime-kuma-setup.sh - unattended first run for Uptime Kuma
#
#  WHY THIS EXISTS
#  --------------
#  A freshly pulled Uptime Kuma container is COMPLETELY unconfigured: no user,
#  no monitors and no status page. The first person to open :3001 - a visitor
#  tapping the "Status" tile on the landing page - is shown a setup wizard that
#  asks them to create an admin account. That is not a demonstration, it is a
#  security hole with a friendly font.
#
#  This script does what the wizard would, but deliberately:
#    * creates the admin account, with a password from config/secrets.env
#      (never a hardcoded default);
#    * adds a monitor for each part of the visitor path - the landing page,
#      Nextcloud, Jellyfin and Kuma itself, all reached THROUGH the portal
#      gateway, so a green row proves the whole chain works;
#    * publishes a status page at /status/<slug> and adds the monitors to it;
#    * restarts Kuma once so it picks the new rows up.
#
#  Kuma has no supported REST API for first-run setup, so this writes the rows
#  into its SQLite database directly, then restarts it. Every write is
#  "insert only if missing", so re-running changes nothing.
#
#  MODES
#  -----
#    (default)   provision everything that is missing, then verify
#    --check     report state, change nothing
#    --howto     explain what is created and where to see it
#
#  Run it AFTER 04-deploy.sh (the container must be up) and put it next to
#  10-jellyfin-setup.sh in the bring-up sequence.
# ==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/config/project.env"
SECRETS="$ROOT/config/secrets.env"
# shellcheck source=/dev/null
[[ -f "$SECRETS" ]] && source "$SECRETS"

KUMA_CONTAINER="ad_uptime_kuma"
KUMA_DB="/app/data/kuma.db"
SLUG="${KUMA_STATUS_SLUG:-annualday}"

MODE="build"
case "${1:-}" in
  --check) MODE="check" ;;
  --howto) MODE="howto" ;;
  "")      MODE="build" ;;
  -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
  *) echo "unknown option: $1 (try --howto)" >&2; exit 2 ;;
esac

say()  { printf '   %s\n' "$*"; }
ok()   { printf '  \033[32m[ok]\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }
head2(){ printf '\n== %s\n' "$*"; }

# ------------------------------------------------------------------------------
# The monitors. Each one is reached THROUGH the portal gateway on the docker
# network, because that is the path a visitor's browser takes; a green row here
# means the gateway, the app and the service behind it are all answering. Kuma
# talks to the `portal` container by its compose service name.
# ------------------------------------------------------------------------------
monitor_name() { printf '%s' "${1%%|*}"; }
# The mDNS name Nextcloud is configured to trust. Nextcloud rejects any request
# whose Host is not in trusted_domains with HTTP 400, and a monitor talking to
# `portal:8080` sends Host `portal`, so the Nextcloud check MUST present the
# visitor's hostname. This is the same value 09-portal.sh --prepare installs.
MDNS_NAME="$(hostname -s 2>/dev/null || echo annualday).local"
# split_spec sets M_NAME / M_URL / M_HEADERS from a "name|url|headers" entry.
# "-" means "send no custom headers".
split_spec() {
  M_NAME="${1%%|*}"; local rest="${1#*|}"
  M_URL="${rest%%|*}"
  M_HEADERS="${rest#*|}"
  if [[ "$M_HEADERS" == "$rest" ]]; then M_HEADERS="-"; fi
  return 0
}
MONITORS=(
  "Visitor portal|http://portal:80/health|-"
  "Nextcloud|http://portal:${NEXTCLOUD_PORT}/status.php|{\"Host\":\"${MDNS_NAME}\"}"
  "Jellyfin|http://portal:${JELLYFIN_PORT}/health|-"
  "Uptime Kuma|http://localhost:${KUMA_PORT}/|-"
)

# ------------------------------------------------------------------------------
if [[ "$MODE" == "howto" ]]; then
  cat <<EOF

  What this script creates
  ------------------------
  Admin account   : \${KUMA_ADMIN_USER:-admin} (password in config/secrets.env)
  Status page     : http://<name>:${KUMA_PORT}/status/${SLUG}
  Monitors:
$(for s in "${MONITORS[@]}"; do split_spec "$s"; printf '                    - %s  (%s)\n' "$M_NAME" "$M_URL"; done)

  The landing page and the QR code point at /status/${SLUG}, NOT at the Kuma
  root - the root is the admin login, which a visitor must never see.

  The admin password is generated with 'openssl rand -hex 24' into
  config/secrets.env (mode 600) by 02-setup-storage.sh. To change it after the
  fact, delete the kuma user row and re-run:
      docker exec ad_uptime_kuma sqlite3 ${KUMA_DB} "delete from user;"
      bash scripts/12-uptime-kuma-setup.sh
EOF
  exit 0
fi

# ------------------------------------------------------------------------------
docker info >/dev/null 2>&1 || die "cannot talk to the docker daemon (run this with docker access, e.g. via 'sg docker -c ...')"
docker inspect -f '{{.State.Running}}' "$KUMA_CONTAINER" >/dev/null 2>&1 \
  || die "${KUMA_CONTAINER} is not present - run 04-deploy.sh first"

# A tiny wrapper so every query waits briefly for the DB lock Kuma itself holds
# (Kuma runs SQLite in WAL mode; a bare write from another process can otherwise
# fail with 'database is locked').
ksql() { docker exec "$KUMA_CONTAINER" sqlite3 -cmd ".timeout 5000" "$KUMA_DB" "$1"; }

wait_kuma() {
  local code
  for _ in $(seq 1 60); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${KUMA_PORT}/" 2>/dev/null || echo 000)"
    [[ "$code" == "200" || "$code" == "302" ]] && return 0
    sleep 2
  done
  return 1
}

# Secrets may be missing on an install that predates this script. Create them
# the same way 02-setup-storage.sh does rather than dying, so the script is
# usable on an existing box.
ensure_secret() {  # key  default|gen
  local key="$1" val="$2"
  grep -qE "^${key}=" "$SECRETS" 2>/dev/null && return 0
  [[ "$val" == "gen" ]] && val="$(openssl rand -hex 24)"
  printf '%s=%s\n' "$key" "$val" >> "$SECRETS"
  chmod 600 "$SECRETS"
  warn "${key} was missing; generated and appended to config/secrets.env"
}

# ==============================================================================
# --check
# ==============================================================================
if [[ "$MODE" == "check" ]]; then
  head2 "Uptime Kuma check"
  users="$(ksql 'SELECT count(*) FROM user;')"
  [[ "$users" -ge 1 ]] && ok "admin account exists" \
                       || die "no admin account - a visitor would see the setup wizard"
  for spec in "${MONITORS[@]}"; do
    n="$(monitor_name "$spec")"
    c="$(ksql "SELECT count(*) FROM monitor WHERE name='$(printf '%s' "$n" | sed "s/'/''/g")';")"
    [[ "$c" -ge 1 ]] && ok "monitor present: $n" || warn "monitor missing: $n"
  done
  sp="$(ksql "SELECT id FROM status_page WHERE slug='$SLUG' AND published=1;")"
  [[ -n "$sp" ]] && ok "status page published at /status/$SLUG" \
                 || die "status page '$SLUG' is missing or unpublished"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://127.0.0.1:${KUMA_PORT}/status/${SLUG}" || echo 000)"
  [[ "$code" == "200" ]] && ok "public status page answers HTTP 200" \
                         || die "public status page returned $code"
  exit 0
fi

# ==============================================================================
# provisioning
# ==============================================================================
echo
echo "  =============================================================="
echo "   Uptime Kuma first-run setup"
echo "  =============================================================="

wait_kuma || die "Uptime Kuma did not answer on port ${KUMA_PORT}"

changed=0

head2 "Admin account"
users="$(ksql 'SELECT count(*) FROM user;')"
if [[ "$users" -eq 0 ]]; then
  ensure_secret KUMA_ADMIN_USER "admin"
  ensure_secret KUMA_ADMIN_PASSWORD "gen"
  # Source again so the just-generated values are in scope.
  # shellcheck source=/dev/null
  source "$SECRETS"
  kuser="${KUMA_ADMIN_USER:-admin}"
  kpass="${KUMA_ADMIN_PASSWORD:-}"
  [[ -n "$kpass" ]] || die "KUMA_ADMIN_PASSWORD is empty"
  # Hash with Kuma's OWN bcryptjs, so the digest format is guaranteed to match.
  hash="$(docker exec -e AD_PW="$kpass" "$KUMA_CONTAINER" \
          node -e 'const b=require("bcryptjs");process.stdout.write(b.hashSync(process.env.AD_PW,10))')"
  [[ -n "$hash" ]] || die "could not hash the password inside the container"
  ksql "INSERT INTO user (username, password, active) VALUES ('$(printf '%s' "$kuser" | sed "s/'/''/g")', '$hash', 1);"
  ok "created admin account '${kuser}' (password in config/secrets.env)"
  changed=1
else
  ok "admin account already exists (kept)"
fi

# shellcheck source=/dev/null
source "$SECRETS"
kuser="${KUMA_ADMIN_USER:-admin}"
uid="$(ksql "SELECT id FROM user WHERE username='$(printf '%s' "$kuser" | sed "s/'/''/g")' LIMIT 1;")"
[[ -n "$uid" ]] || uid="$(ksql 'SELECT id FROM user ORDER BY id LIMIT 1;')"
[[ -n "$uid" ]] || die "no usable admin user row"

head2 "Monitors"
for spec in "${MONITORS[@]}"; do
  split_spec "$spec"
  n="$M_NAME"; u="$M_URL"
  esc="$(printf '%s' "$n" | sed "s/'/''/g")"
  if [[ "$M_HEADERS" == "-" ]]; then hdr_sql="NULL"; hdr_want=""
  else hdr_sql="'$(printf '%s' "$M_HEADERS" | sed "s/'/''/g")'"; hdr_want="$M_HEADERS"; fi

  row="$(ksql "SELECT id FROM monitor WHERE name='$esc' LIMIT 1;")"
  if [[ -n "$row" ]]; then
    cur="$(ksql "SELECT coalesce(headers,'') FROM monitor WHERE id=$row;")"
    if [[ "$cur" != "$hdr_want" ]]; then
      ksql "UPDATE monitor SET headers=$hdr_sql, url='$u' WHERE id=$row;"
      ok "monitor updated: $n (url/headers refreshed)"
      changed=1
    else
      ok "monitor exists: $n"
    fi
    continue
  fi
  # 60s interval: frequent enough to look live, light enough for a 4 GB Pi that
  # is also serving video. 'http' type, expect any 2xx.
  ksql "INSERT INTO monitor
          (name, active, user_id, interval, url, type, headers,
           maxretries, upside_down, ignore_tls, maxredirects,
           accepted_statuscodes_json, method)
        VALUES
          ('$esc', 1, $uid, 60, '$u', 'http', $hdr_sql,
           0, 0, 0, 10, '[\"200-299\"]', 'GET');"
  ok "monitor added: $n -> $u"
  changed=1
done

head2 "Public status page"
spid="$(ksql "SELECT id FROM status_page WHERE slug='$SLUG' LIMIT 1;")"
if [[ -z "$spid" ]]; then
  ksql "INSERT INTO status_page
          (slug, title, description, icon, theme, published,
           search_engine_index, show_tags, show_powered_by, show_certificate_expiry)
        VALUES
          ('$SLUG', 'NexVault',
           'Live status of the services running on this Raspberry Pi 5.',
           '/icon.svg', 'auto', 1, 0, 0, 1, 0);"
  spid="$(ksql "SELECT id FROM status_page WHERE slug='$SLUG' LIMIT 1;")"
  ok "status page created: /status/$SLUG"
  changed=1
else
  ok "status page exists: /status/$SLUG"
fi
[[ -n "$spid" ]] || die "could not create the status page"

gid="$(ksql "SELECT id FROM \"group\" WHERE status_page_id=$spid ORDER BY id LIMIT 1;")"
if [[ -z "$gid" ]]; then
  ksql "INSERT INTO \"group\" (name, public, active, weight, status_page_id)
        VALUES ('NexVault services', 1, 1, 1000, $spid);"
  gid="$(ksql "SELECT id FROM \"group\" WHERE status_page_id=$spid ORDER BY id LIMIT 1;")"
  ok "added the public group 'NexVault services'"
  changed=1
fi

w=1000
for spec in "${MONITORS[@]}"; do
  n="$(monitor_name "$spec")"
  esc="$(printf '%s' "$n" | sed "s/'/''/g")"
  mid="$(ksql "SELECT id FROM monitor WHERE name='$esc' LIMIT 1;")"
  [[ -n "$mid" ]] || continue
  if [[ "$(ksql "SELECT count(*) FROM monitor_group WHERE monitor_id=$mid AND group_id=$gid;")" -eq 0 ]]; then
    ksql "INSERT INTO monitor_group (monitor_id, group_id, weight, send_url) VALUES ($mid, $gid, $w, 0);"
    changed=1
  fi
  w=$((w + 100))
done
ok "monitors are linked to the status page"

# Kuma builds its monitor list in memory at startup and does not watch the DB,
# so rows added underneath it only take effect after a restart.
if [[ "$changed" -eq 1 ]]; then
  head2 "Restarting Kuma so it loads the new rows"
  docker restart "$KUMA_CONTAINER" >/dev/null
  wait_kuma || die "Uptime Kuma did not come back after the restart"
  ok "restarted"
else
  head2 "Nothing to change"
  say "Kuma was already provisioned; leaving it running"
fi

# Give the status page a moment to start serving heartbeats.
sleep 3
head2 "Verifying"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${KUMA_PORT}/status/${SLUG}" || echo 000)"
[[ "$code" == "200" ]] || die "public status page returned $code"
ok "public status page: http://127.0.0.1:${KUMA_PORT}/status/${SLUG} (HTTP 200)"

api="$(curl -s --max-time 10 "http://127.0.0.1:${KUMA_PORT}/api/status-page/${SLUG}" || true)"
missing=0
for spec in "${MONITORS[@]}"; do
  n="$(monitor_name "$spec")"
  grep -qF "\"$n\"" <<<"$api" || { warn "not visible on the page yet: $n"; missing=1; }
done
[[ "$missing" -eq 0 ]] && ok "all ${#MONITORS[@]} monitors are published on the page"

echo
ok "Uptime Kuma is ready. Visitor URL: http://<name>:${KUMA_PORT}/status/${SLUG}"
