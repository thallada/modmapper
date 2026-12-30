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
        curl -fsS -m 10 --retry 5 --data-raw "$data" "https://hc-ping.com/${HEALTHCHECK_PING_KEY}/modmapper-sync${endpoint}?rid=${RID}" >/dev/null || true
    else
        curl -fsS -m 10 --retry 5 "https://hc-ping.com/${HEALTHCHECK_PING_KEY}/modmapper-sync${endpoint}?rid=${RID}" >/dev/null || true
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

# Cache-Control stored on every uploaded object. Browsers keep data for an hour;
# Cloudflare's edge keeps it for a week (s-maxage), which is safe because the
# edge cache is purged after every sync below. All of this data can change on a
# nightly update (plugin JSON grows as new files containing a plugin are found),
# so nothing is marked immutable.
# Without purge credentials, fall back to a short lifetime so stale data can't
# linger at the edge.
if [ -n "${CLOUDFLARE_ZONE_ID}" ] && [ -n "${CLOUDFLARE_PURGE_TOKEN}" ]; then
    DEFAULT_CACHE_CONTROL="public, max-age=3600, s-maxage=604800, stale-while-revalidate=86400"
else
    DEFAULT_CACHE_CONTROL="public, max-age=3600"
fi
CACHE_CONTROL="${STATIC_SERVER_CACHE_CONTROL:-$DEFAULT_CACHE_CONTROL}"

sync_dir() {
    rclone sync --fast-list --checksum --transfers 32 --checkers 32 \
        --header-upload "Cache-Control: ${CACHE_CONTROL}" \
        "$1" "${STATIC_SERVER_REMOTE}:$2"
}

sync_dir cells ${STATIC_SERVER_CELLS_BUCKET}
sync_dir mods ${STATIC_SERVER_MODS_BUCKET}
sync_dir plugins_data ${STATIC_SERVER_PLUGINS_BUCKET}
sync_dir files ${STATIC_SERVER_FILES_BUCKET}

# Purge Cloudflare's edge cache for the data hostnames so the new data is served
# immediately. Skipped until CLOUDFLARE_ZONE_ID and CLOUDFLARE_PURGE_TOKEN (a token
# with only the Zone > Cache Purge permission) are set in .env.
if [ -n "${CLOUDFLARE_ZONE_ID}" ] && [ -n "${CLOUDFLARE_PURGE_TOKEN}" ]; then
    PURGE_HOSTS="${CLOUDFLARE_PURGE_HOSTS:-cells.modmapper.com,mods.modmapper.com,plugins.modmapper.com,files.modmapper.com}"
    purge_body=$(jq -cn --arg hosts "$PURGE_HOSTS" '{hosts: ($hosts | split(","))}')
    curl -fsS -m 30 --retry 5 -X POST \
        "https://api.cloudflare.com/client/v4/zones/${CLOUDFLARE_ZONE_ID}/purge_cache" \
        -H "Authorization: Bearer ${CLOUDFLARE_PURGE_TOKEN}" \
        -H "Content-Type: application/json" \
        --data "$purge_body" | jq -e '.success' >/dev/null
fi

# Send success ping
ping_healthcheck ""
