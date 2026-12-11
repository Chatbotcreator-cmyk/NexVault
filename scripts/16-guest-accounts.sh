#!/usr/bin/env bash
# ==============================================================================
#  16-guest-accounts.sh  --  NexVault
#
#  Visitor accounts are created on demand by the portal provisioner. This is the
#  operator's window into that pool:
#
#    bash scripts/16-guest-accounts.sh --list     # who has an account?
#    bash scripts/16-guest-accounts.sh --purge    # delete every visitor account
#
#  --purge removes only names beginning with "guest" or "demo-" from Nextcloud
#  and Jellyfin, then clears the local registry. The admin account and any real
#  accounts are never touched. It asks for confirmation unless --yes is given.
# ==============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
source "$ROOT/config/project.env"

MODE=""; YES=0
for arg in "$@"; do
  case "$arg" in
    --list)  MODE=list ;;
    --purge) MODE=purge ;;
    --yes|-y) YES=1 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "$MODE" ]] || { sed -n '2,16p' "$0"; exit 2; }

if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx ad_provisioner; then
  echo "ad_provisioner is not running. Start it with scripts/04-deploy.sh." >&2
  exit 1
fi

if [[ "$MODE" == "list" ]]; then
  docker exec ad_provisioner python /app/server.py --list
  exit 0
fi

if (( ! YES )); then
  echo "This deletes EVERY visitor account (Nextcloud + Jellyfin) and their files."
  echo "The admin account is not touched."
  read -r -p "Type 'purge' to continue: " answer
  [[ "$answer" == "purge" ]] || { echo "cancelled"; exit 1; }
fi

docker exec ad_provisioner python /app/server.py --purge --yes
