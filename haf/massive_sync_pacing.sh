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
# A context with more than one massive stage (hivemind's MASSIVE_WITH_INDEXES, where it
# restores its indexes near the head) is registered only on a HAF whose hived skips
# contexts that process no blocks (hive.massive_sync_contexts().processing_blocks):
# an older hived would wait for it there until its max pause.
#
# HAF_MASSIVE_SYNC_PACING=off clears the registration of each listed context that
# exists (hive.app_clear_massive_sync_pacing), then exits 0.  Exits 0 without
# registering anything when HAF has no pacing function.
#
# Connection settings come from the libpq environment (PGHOST, PGUSER, ...).
#   HAF_MASSIVE_SYNC_PACING           on | off
#   HAF_MASSIVE_SYNC_PACING_LEAD      default max lead, in blocks
#   HAF_MASSIVE_SYNC_PACING_CONTEXTS  comma-separated context[:max lead] entries
#   HAF_MASSIVE_SYNC_PACING_INTERVAL  seconds between checks for new contexts
set -euo pipefail

PACING="${HAF_MASSIVE_SYNC_PACING:-on}"
LEAD="${HAF_MASSIVE_SYNC_PACING_LEAD:-100000}"
CONTEXTS="${HAF_MASSIVE_SYNC_PACING_CONTEXTS:-haf_stats,hafbe_app,hafbe_bal,btracker_app,reptracker_app,hivemind_app}"
INTERVAL="${HAF_MASSIVE_SYNC_PACING_INTERVAL:-15}"

PACING_FUNCTION="hive.app_set_massive_sync_pacing(hafd.context_name, integer)"
CLEAR_FUNCTION="hive.app_clear_massive_sync_pacing(hafd.context_name)"
# While HAF is not up, the wait logs its last error every this many tries.
WAIT_LOG_EVERY=20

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

# function_exists SIGNATURE: t or f.  to_regtype first: to_regprocedure on a signature
# naming a missing type is an error on some PostgreSQL versions rather than NULL.
function_exists() {
    query "SELECT CASE WHEN to_regtype('hafd.context_name') IS NULL THEN false
                       ELSE to_regprocedure('$1') IS NOT NULL END"
}

######### Configuration #########

case "${PACING}" in
    on|off) ;;
    *) die "HAF_MASSIVE_SYNC_PACING must be on or off, not '${PACING}'" ;;
esac

LEAD_PATTERN='^[1-9][0-9]{0,8}$'
[[ "${LEAD}" =~ ${LEAD_PATTERN} ]] || die "HAF_MASSIVE_SYNC_PACING_LEAD must be a positive integer below 10^9, not '${LEAD}'"
[[ "${INTERVAL}" =~ ^[1-9][0-9]*$ ]] || die "HAF_MASSIVE_SYNC_PACING_INTERVAL must be a positive integer, not '${INTERVAL}'"

read -r -a ENTRIES <<< "${CONTEXTS//,/ }"
[ "${#ENTRIES[@]}" -gt 0 ] || { log "HAF_MASSIVE_SYNC_PACING_CONTEXTS is empty, nothing to do"; exit 0; }
declare -A CONTEXT_LEAD=()
CONTEXT_LIST=()
for entry in "${ENTRIES[@]}"; do
    context="${entry%%:*}"
    lead="${LEAD}"
    [ "${entry}" = "${context}" ] || lead="${entry#*:}"
    # The names are interpolated into SQL, so only identifiers get through.
    [[ "${context}" =~ ^[a-z_][a-z0-9_]*$ ]] || die "HAF_MASSIVE_SYNC_PACING_CONTEXTS: '${entry}' is not a context name"
    [[ "${lead}" =~ ${LEAD_PATTERN} ]] || die "HAF_MASSIVE_SYNC_PACING_CONTEXTS: the max lead of '${entry}' must be a positive integer below 10^9"
    [ -n "${CONTEXT_LEAD[${context}]:-}" ] || CONTEXT_LIST+=("${context}")
    CONTEXT_LEAD[${context}]="${lead}"
done
QUOTED_CONTEXTS=$(printf "'%s'," "${CONTEXT_LIST[@]}")
CONTEXT_ARRAY="ARRAY[${QUOTED_CONTEXTS%,}]"

######### Wait for HAF #########

log "waiting for HAF's database (the hive_fork_manager extension)"
tries=0
until result=$(query "SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'hive_fork_manager')" 2>&1) && [ "${result}" = t ]; do
    tries=$((tries + 1))
    if [ $((tries % WAIT_LOG_EVERY)) -eq 0 ]; then
        [ "${result}" != f ] || result="the hive_fork_manager extension is not installed yet"
        log "still waiting for HAF after ${tries} tries: ${result//$'\n'/ }"
    fi
    sleep "${INTERVAL}"
done
log "HAF's database is up"

######### Off: clear the registrations #########

# A failed query exits 1 (and the service restarts) rather than reading as "unavailable",
# which would leave the whole replay unpaced, or a registration in place.
if [ "${PACING}" = off ]; then
    available=$(function_exists "${CLEAR_FUNCTION}") || die "cannot check for ${CLEAR_FUNCTION}, retrying after a restart"
    if [ "${available}" != t ]; then
        log "HAF_MASSIVE_SYNC_PACING=off and this HAF has no ${CLEAR_FUNCTION}, so no context can be registered: nothing to clear"
        exit 0
    fi
    existing=$(query "SELECT name FROM hafd.contexts WHERE name::text = ANY (${CONTEXT_ARRAY}) ORDER BY name") ||
        die "cannot read hafd.contexts, retrying after a restart"
    while read -r name; do
        [ -n "${name}" ] || continue
        query "SELECT hive.app_clear_massive_sync_pacing('${name}')" > /dev/null ||
            die "clearing the registration of ${name} failed, retrying after a restart"
        log "HAF_MASSIVE_SYNC_PACING=off: cleared the registration of ${name}"
    done <<< "${existing}"
    log "HAF_MASSIVE_SYNC_PACING=off: no listed context is registered"
    exit 0
fi

######### Probe #########

available=$(function_exists "${PACING_FUNCTION}") || die "cannot check for ${PACING_FUNCTION}, retrying after a restart"
if [ "${available}" != t ]; then
    log "unavailable: this HAF has no ${PACING_FUNCTION}, not registering any context"
    exit 0
fi

# The processing_blocks column of hive.massive_sync_contexts() comes with the hived that
# does not pace a context restoring its indexes (haf#589).
skips_idle=$(query "SELECT COALESCE((SELECT 'processing_blocks' = ANY (proargnames) FROM pg_proc
                                     WHERE oid = to_regprocedure('hive.massive_sync_contexts()')::oid), false)") ||
    die "cannot check hive.massive_sync_contexts() for processing_blocks, retrying after a restart"
if [ "${skips_idle}" = t ]; then
    MULTI_MASSIVE="false"
else
    log "this HAF's hive.massive_sync_contexts() has no processing_blocks column, so its hived would hold a context restoring its indexes until its max pause: a context with more than one massive stage is not registered"
    MULTI_MASSIVE="(SELECT count(*) FROM unnest(stages) s WHERE s.min_head_block_distance > 0) > 1"
fi

descriptions=()
for context in "${CONTEXT_LIST[@]}"; do
    descriptions+=("${context}:${CONTEXT_LEAD[${context}]}")
done
log "registering ${descriptions[*]} (context:max lead in blocks) as they appear"

######### Register #########

declare -A REGISTERED_ID=()
declare -A SKIPPED_ID=()
while true; do
    if contexts=$(query "SELECT name, id, ${MULTI_MASSIVE} FROM hafd.contexts WHERE name::text = ANY (${CONTEXT_ARRAY}) ORDER BY name"); then
        while IFS='|' read -r name id multi_massive; do
            [ -n "${name}" ] || continue
            [ "${REGISTERED_ID[${name}]:-}" != "${id}" ] || continue
            if [ "${multi_massive}" = t ]; then
                [ "${SKIPPED_ID[${name}]:-}" = "${id}" ] ||
                    log "not registering ${name} (context id ${id}): it has more than one massive stage and this HAF has no processing_blocks in hive.massive_sync_contexts()"
                SKIPPED_ID[${name}]="${id}"
                continue
            fi
            lead="${CONTEXT_LEAD[${name}]}"
            if query "SELECT hive.app_set_massive_sync_pacing('${name}', ${lead})" > /dev/null; then
                log "registered ${name} (context id ${id}) with a max lead of ${lead} blocks"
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
