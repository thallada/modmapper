#!/bin/bash
set -e
set -o pipefail

# Load environment variables
export $(grep -v '^#' .env | xargs -d '\n')

# Generate UUID for this run
RID=$(cat /proc/sys/kernel/random/uuid)

# Healthchecks.io ping function
ping_healthcheck() {
    local endpoint="$1"
    local data="$2"
    if [ -n "$data" ]; then
        curl -fsS -m 10 --retry 5 --data-raw "$data" "https://hc-ping.com/${HEALTHCHECK_PING_KEY}/modmapper-backup${endpoint}?rid=${RID}" >/dev/null || true
    else
        curl -fsS -m 10 --retry 5 "https://hc-ping.com/${HEALTHCHECK_PING_KEY}/modmapper-backup${endpoint}?rid=${RID}" >/dev/null || true
    fi
}

# Send failure notification with logs
send_failure() {
    local logs=""
    if [ -f logs/modmapper.log ]; then
        logs=$(tail --bytes=100000 logs/modmapper.log)
    fi
    ping_healthcheck "/fail" "$logs"
    exit 1
}

# Trap to catch failures
trap send_failure ERR

# Send start ping
ping_healthcheck "/start"

# Incrementally back up the plugins directory to a restic repository. Only files
# added or changed since the last snapshot are read, compressed, and uploaded.
# Run at low CPU/IO priority with limited parallelism so the server stays responsive.
backup_plugins() {
    local repo="$1"
    local restic="nice -n 19 ionice -c3 restic -r $repo --retry-lock 2h"
    GOMAXPROCS=2 $restic backup plugins --tag plugins --one-file-system
    GOMAXPROCS=2 $restic forget --tag plugins --keep-daily 7 --keep-weekly 4 --keep-monthly 6
    # The plugins directory only grows, so pruning rarely frees anything; do it weekly.
    if [ "$(date +%u)" = 7 ]; then
        GOMAXPROCS=2 $restic prune
    fi
}

mkdir -p backups
backup_plugins "$PLUGINS_RESTIC_REPO"
pg_dump -h localhost -U modmapper -Fc modmapper > backups/modmapper-$(date +'%Y-%m-%d').dump
find backups/modmapper-*.dump -mtime +30 -type f -delete
# Only the database dumps are synced here; plugins are backed up with restic above.
# Files excluded by --include are left untouched on the remote (not deleted).
rclone sync backups ${BACKUP_SERVER_REMOTE}:${BACKUP_SERVER_BUCKET} --include 'modmapper-*.dump'

# Send success ping
ping_healthcheck ""
