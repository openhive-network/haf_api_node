#!/bin/bash
# Registers HAF app contexts for massive-sync pacing (hive.app_set_massive_sync_pacing):
# hived then pauses whenever it gets more than the max lead of blocks ahead of a
# registered app that is in massive sync, so the heavy apps replay together with it.
#
# Runs for the life of the stack: every interval it registers each listed context
# that exists and was not yet registered under its current id.  An app reinstall
# drops its context and creates a new one with a new id, which is then registered
# again; a context whose app is not running is simply never seen.  Registering is
# idempotent, so a restart of this service re-registers every context once.
#
# Exits 0 without registering anything when HAF_MASSIVE_SYNC_PACING=off or when
# HAF has no pacing function.
#
# Connection settings come from the libpq environment (PGHOST, PGUSER, ...).
#   HAF_MASSIVE_SYNC_PACING           on | off
#   HAF_MASSIVE_SYNC_PACING_LEAD      max lead, in blocks
#   HAF_MASSIVE_SYNC_PACING_CONTEXTS  comma-separated context names
#   HAF_MASSIVE_SYNC_PACING_INTERVAL  seconds between checks for new contexts
set -euo pipefail

PACING="${HAF_MASSIVE_SYNC_PACING:-on}"
LEAD="${HAF_MASSIVE_SYNC_PACING_LEAD:-100000}"
CONTEXTS="${HAF_MASSIVE_SYNC_PACING_CONTEXTS:-haf_stats,hafbe_app,hafbe_bal,reptracker_app,hivemind_app}"
INTERVAL="${HAF_MASSIVE_SYNC_PACING_INTERVAL:-15}"

PACING_FUNCTION="hive.app_set_massive_sync_pacing(hafd.context_name, integer)"

log() {
    echo "$(date -u '+%Y-%m-%d %H:%M:%S') massive-sync pacing: $*"
}

die() {
    log "$*"
    exit 1
}

query() {
    psql --no-psqlrc --quiet --tuples-only --no-align --set ON_ERROR_STOP=1 --command "$1"
}

######### Configuration #########

case "${PACING}" in
    on) ;;
    off)
        log "HAF_MASSIVE_SYNC_PACING=off, not registering any context"
        exit 0 ;;
    *) die "HAF_MASSIVE_SYNC_PACING must be on or off, not '${PACING}'" ;;
esac

[[ "${LEAD}" =~ ^[1-9][0-9]{0,8}$ ]] || die "HAF_MASSIVE_SYNC_PACING_LEAD must be a positive integer below 10^9, not '${LEAD}'"
[[ "${INTERVAL}" =~ ^[1-9][0-9]*$ ]] || die "HAF_MASSIVE_SYNC_PACING_INTERVAL must be a positive integer, not '${INTERVAL}'"

read -r -a CONTEXT_LIST <<< "${CONTEXTS//,/ }"
[ "${#CONTEXT_LIST[@]}" -gt 0 ] || { log "HAF_MASSIVE_SYNC_PACING_CONTEXTS is empty, not registering any context"; exit 0; }
for context in "${CONTEXT_LIST[@]}"; do
    # The names are interpolated into SQL, so only identifiers get through.
    [[ "${context}" =~ ^[a-z_][a-z0-9_]*$ ]] || die "HAF_MASSIVE_SYNC_PACING_CONTEXTS: '${context}' is not a context name"
done
QUOTED_CONTEXTS=$(printf "'%s'," "${CONTEXT_LIST[@]}")
CONTEXT_ARRAY="ARRAY[${QUOTED_CONTEXTS%,}]"

######### Wait for HAF #########

until [ "$(query "SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'hive_fork_manager')" 2>/dev/null)" = t ]; do
    sleep "${INTERVAL}"
done

# to_regtype first: to_regprocedure on a signature naming a missing type is an error
# on some PostgreSQL versions rather than NULL.
# A failed query exits 1 (and the service restarts) rather than reading as "unavailable",
# which would leave the whole replay unpaced.
available=$(query "SELECT CASE WHEN to_regtype('hafd.context_name') IS NULL THEN false
                               ELSE to_regprocedure('${PACING_FUNCTION}') IS NOT NULL END") ||
    die "cannot check for ${PACING_FUNCTION}, retrying after a restart"
if [ "${available}" != t ]; then
    log "unavailable: this HAF has no ${PACING_FUNCTION}, not registering any context"
    exit 0
fi

log "registering ${CONTEXT_LIST[*]} with a max lead of ${LEAD} blocks as they appear"

######### Register #########

declare -A REGISTERED_ID=()
while true; do
    if contexts=$(query "SELECT name, id FROM hafd.contexts WHERE name::text = ANY (${CONTEXT_ARRAY}) ORDER BY name"); then
        while IFS='|' read -r name id; do
            [ -n "${name}" ] || continue
            [ "${REGISTERED_ID[${name}]:-}" != "${id}" ] || continue
            if query "SELECT hive.app_set_massive_sync_pacing('${name}', ${LEAD})" > /dev/null; then
                log "registered ${name} (context id ${id}) with a max lead of ${LEAD} blocks"
                REGISTERED_ID[${name}]="${id}"
            else
                log "registering ${name} (context id ${id}) failed, retrying in ${INTERVAL}s"
            fi
        done <<< "${contexts}"
    else
        log "cannot read hafd.contexts, retrying in ${INTERVAL}s"
    fi
    sleep "${INTERVAL}"
done
