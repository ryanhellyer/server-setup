#!/usr/bin/env bash
# =============================================================================
# spam-destroyer-sync.sh — fold spam-destroyer.com's Redis analytics into SQL.
#
#   sudo bash scripts/spam-destroyer-sync.sh
#
# The Node app only buffers hits in Redis (`analytics:hit:*`, DB 0) until its
# own sync writes them to MariaDB; the app has no background daemon. This
# script ticks that sync every 15 minutes (server-spam-sync.timer, installed by
# scripts/install-systemd.sh) by running the app's npm script inside its own
# container, so the app's .env and its database/Redis network are used.
#
# Guards:
#   - no-op when the container or the app is absent (fresh install, or after a
#     rollback), so the timer is harmless before and after the cutover;
#   - flock so a slow sync cannot run on top of itself;
#   - never flushes Redis: the PHP analytics keys (`laravel-database-analytics:`)
#     share DB 0 and belong to the old app.
#
# Do NOT add this to the Laravel scheduler — that runs inside php-fpm against
# the PHP app, which stops receiving traffic at the cutover.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f .env ] && set -a && source .env && set +a
source scripts/lib-containers.sh

APP_DIR=spam-destroyer-node
LOG_DIR=/var/log/server-setup
mkdir -p "$LOG_DIR" 2>/dev/null || true
LOG="$LOG_DIR/spam-destroyer-sync.log"
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG" 2>/dev/null || true; }

podman container exists "$CONTAINER_SPAM_DESTROYER" 2>/dev/null \
  || { log "spam-destroyer container absent — skipped"; exit 0; }
podman exec "$CONTAINER_SPAM_DESTROYER" sh -c "[ -f /var/www/$APP_DIR/package.json ]" 2>/dev/null \
  || { log "app not deployed yet — skipped"; exit 0; }

# Overlap guard (fd 9 is released when the script exits).
exec 9>"${TMPDIR:-/tmp}/spam-destroyer-sync.lock"
flock -n 9 || { log "previous sync still running — skipped"; exit 0; }

if podman exec -u 0 -w "/var/www/$APP_DIR" "$CONTAINER_SPAM_DESTROYER" \
     npm run --silent analytics:sync >>"$LOG" 2>&1; then
  log "analytics:sync OK"
else
  log "analytics:sync FAILED (see the lines above)"
  exit 1
fi
