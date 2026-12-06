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
# exists (hive.app_clear_massive_sync_pacing).  Nothing is registered when HAF has no
# pacing function.
#
# It also switches PostgreSQL's background writer, checkpoint and I/O worker settings:
# while HAF is not live or a listed context that exists is not in its live stage (massive
# sync), it sets the HAF_MASSIVE_SYNC_PG_* values with ALTER SYSTEM and reloads the
# configuration; once HAF and every such context are live it resets them, so the
# values of haf_postgresql_conf.d apply again.  postgresql.auto.conf is read last, so
# it wins while they are set.  The service owns these parameters in
# postgresql.auto.conf: on a start against a live node, and with
# HAF_MASSIVE_SYNC_PG_SETTINGS=off, it resets any of them found there (a leftover of a
# stop mid-sync) and sets nothing.  An empty value leaves its parameter at the live value.
#
# Exits 0 once neither registering nor the settings switch has anything left to do.
#
# Connection settings come from the libpq environment (PGHOST, PGUSER, ...); switching
# the settings needs a superuser.
#   HAF_MASSIVE_SYNC_PACING           on | off
#   HAF_MASSIVE_SYNC_PACING_LEAD      default max lead, in blocks
#   HAF_MASSIVE_SYNC_PACING_CONTEXTS  comma-separated context[:max lead] entries
#   HAF_MASSIVE_SYNC_PACING_INTERVAL  seconds between checks for new contexts and stage changes
#   HAF_MASSIVE_SYNC_PG_SETTINGS      on | off
#   HAF_MASSIVE_SYNC_PG_<PARAMETER>   the massive-sync value of each parameter in PG_SETTINGS below
set -euo pipefail

PACING="${HAF_MASSIVE_SYNC_PACING:-on}"
LEAD="${HAF_MASSIVE_SYNC_PACING_LEAD:-100000}"
CONTEXTS="${HAF_MASSIVE_SYNC_PACING_CONTEXTS:-haf_stats,hafbe_app,hafbe_bal,btracker_app,reptracker_app,hivemind_app}"
INTERVAL="${HAF_MASSIVE_SYNC_PACING_INTERVAL:-15}"
PG_SWITCH="${HAF_MASSIVE_SYNC_PG_SETTINGS:-on}"

# parameter, its environment variable, default massive-sync value, value pattern.  The
# defaults let the background writer clean far ahead of the backends (a round every 10ms
# instead of 200ms, ten times the recent allocation rate), space checkpoints out and give
# the heap reads of the index builds more I/O workers (io_method=worker only); the live
# values come from pgtune.conf.  "-" defaults are empty: the live value stays.
PG_SETTINGS=(
    "bgwriter_delay HAF_MASSIVE_SYNC_PG_BGWRITER_DELAY 10ms ^[1-9][0-9]*(ms|s)?$"
    "bgwriter_lru_maxpages HAF_MASSIVE_SYNC_PG_BGWRITER_LRU_MAXPAGES 10000 ^[0-9]+$"
    "bgwriter_lru_multiplier HAF_MASSIVE_SYNC_PG_BGWRITER_LRU_MULTIPLIER 10 ^[0-9]+(\.[0-9]+)?$"
    "max_wal_size HAF_MASSIVE_SYNC_PG_MAX_WAL_SIZE 64GB ^[1-9][0-9]*(kB|MB|GB|TB)?$"
    "checkpoint_timeout HAF_MASSIVE_SYNC_PG_CHECKPOINT_TIMEOUT - ^[1-9][0-9]*(s|min|h|d)?$"
    "checkpoint_completion_target HAF_MASSIVE_SYNC_PG_CHECKPOINT_COMPLETION_TARGET - ^(0(\.[0-9]+)?|1(\.0+)?)$"
    "io_workers HAF_MASSIVE_SYNC_PG_IO_WORKERS 12 ^([1-9]|[12][0-9]|3[0-2])$"
)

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

# pg_settings_command SQL...: runs each statement on its own (ALTER SYSTEM cannot run in a
# transaction block), then reloads the configuration.
pg_settings_command() {
    local args=() statement
    for statement in "$@"; do args+=(--command "${statement}"); done
    psql --no-psqlrc --quiet --tuples-only --no-align --set ON_ERROR_STOP=1 \
        "${args[@]}" --command "SELECT pg_reload_conf()" > /dev/null
}

# reset_pg_settings WHY: resets the managed parameters postgresql.auto.conf holds.
# Returns 1 when that fails.
reset_pg_settings() {
    local present statements=() name
    present=$(query "SELECT DISTINCT name FROM pg_file_settings
                     WHERE sourcefile LIKE '%/postgresql.auto.conf' AND name = ANY (${PG_NAME_ARRAY})
                     ORDER BY name") || { log "$1: cannot read postgresql.auto.conf's settings, retrying in ${INTERVAL}s"; return 1; }
    if [ -z "${present}" ]; then
        log "$1: postgresql.auto.conf holds no massive-sync setting"
        return 0
    fi
    while read -r name; do statements+=("ALTER SYSTEM RESET ${name}"); done <<< "${present}"
    pg_settings_command "${statements[@]}" || { log "$1: resetting ${present//$'\n'/ } failed, retrying in ${INTERVAL}s"; return 1; }
    log "$1: reset ${present//$'\n'/ } to the values of haf_postgresql_conf.d"
}

# apply_pg_settings WHY: sets the massive-sync values, resetting a parameter whose value is empty.
# A parameter this server does not know (io_workers before PostgreSQL 18) is skipped.
apply_pg_settings() {
    local statements=() values=() skipped=() known name
    known=$(query "SELECT string_agg(name, ' ') FROM pg_settings WHERE name = ANY (${PG_NAME_ARRAY})") ||
        { log "$1: cannot read pg_settings, retrying in ${INTERVAL}s"; return 1; }
    for name in "${PG_NAMES[@]}"; do
        if [[ " ${known} " != *" ${name} "* ]]; then
            skipped+=("${name}")
        elif [ -n "${PG_VALUE[${name}]}" ]; then
            statements+=("ALTER SYSTEM SET ${name} = '${PG_VALUE[${name}]}'")
            values+=("${name}=${PG_VALUE[${name}]}")
        else
            statements+=("ALTER SYSTEM RESET ${name}")
        fi
    done
    pg_settings_command "${statements[@]}" || { log "$1: setting ${values[*]} failed, retrying in ${INTERVAL}s"; return 1; }
    log "$1: set ${values[*]:-nothing (every value is empty)}${skipped[*]:+; this PostgreSQL has no ${skipped[*]}, left out}"
}

# switch_pg_settings: applies or resets the massive-sync settings when the phase changes.
PG_PHASE=""
switch_pg_settings() {
    local state ready not_live
    state=$(query "SELECT hive.is_instance_ready(),
                          (SELECT string_agg(name, ',' ORDER BY name) FROM hafd.contexts
                           WHERE name::text = ANY (${CONTEXT_ARRAY}) AND stages IS NOT NULL
                             AND ((loop).current_stage IS NULL OR ((loop).current_stage).name <> 'live'))") ||
        { log "cannot read HAF's and the contexts' stages, retrying in ${INTERVAL}s"; return 0; }
    IFS='|' read -r ready not_live <<< "${state}"
    if [ "${ready}" = t ] && [ -z "${not_live}" ]; then
        [ "${PG_PHASE}" != live ] || return 0
        reset_pg_settings "HAF and every listed context are live" && PG_PHASE=live
    else
        [ "${PG_PHASE}" != sync ] || return 0
        local why="massive sync"
        [ "${ready}" = t ] || why="${why}, HAF not live"
        [ -z "${not_live}" ] || why="${why}, not live: ${not_live}"
        apply_pg_settings "${why}" && PG_PHASE=sync
    fi
    return 0
}

######### Configuration #########

case "${PACING}" in
    on|off) ;;
    *) die "HAF_MASSIVE_SYNC_PACING must be on or off, not '${PACING}'" ;;
esac
case "${PG_SWITCH}" in
    on|off) ;;
    *) die "HAF_MASSIVE_SYNC_PG_SETTINGS must be on or off, not '${PG_SWITCH}'" ;;
esac

# The values are interpolated into SQL, so each must match its pattern.  Set but empty
# leaves the parameter at its live value; unset takes the default.
declare -A PG_VALUE=()
PG_NAMES=()
for spec in "${PG_SETTINGS[@]}"; do
    read -r name variable default pattern <<< "${spec}"
    [ "${default}" != - ] || default=""
    value="${!variable-${default}}"
    [ -z "${value}" ] || [[ "${value}" =~ ${pattern} ]] || die "${variable} must match ${pattern}, not '${value}'"
    PG_NAMES+=("${name}")
    PG_VALUE[${name}]="${value}"
done
QUOTED_NAMES=$(printf "'%s'," "${PG_NAMES[@]}")
PG_NAME_ARRAY="ARRAY[${QUOTED_NAMES%,}]"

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
REGISTER=true
if [ "${PACING}" = off ]; then
    REGISTER=false
    available=$(function_exists "${CLEAR_FUNCTION}") || die "cannot check for ${CLEAR_FUNCTION}, retrying after a restart"
    if [ "${available}" != t ]; then
        log "HAF_MASSIVE_SYNC_PACING=off and this HAF has no ${CLEAR_FUNCTION}, so no context can be registered: nothing to clear"
    else
        existing=$(query "SELECT name FROM hafd.contexts WHERE name::text = ANY (${CONTEXT_ARRAY}) ORDER BY name") ||
            die "cannot read hafd.contexts, retrying after a restart"
        while read -r name; do
            [ -n "${name}" ] || continue
            query "SELECT hive.app_clear_massive_sync_pacing('${name}')" > /dev/null ||
                die "clearing the registration of ${name} failed, retrying after a restart"
            log "HAF_MASSIVE_SYNC_PACING=off: cleared the registration of ${name}"
        done <<< "${existing}"
        log "HAF_MASSIVE_SYNC_PACING=off: no listed context is registered"
    fi
fi

######### Off: reset the settings #########

if [ "${PG_SWITCH}" = off ]; then
    reset_pg_settings "HAF_MASSIVE_SYNC_PG_SETTINGS=off" || die "retrying after a restart"
    if [ "${REGISTER}" = false ]; then
        exit 0
    fi
fi

######### Probe #########

if [ "${REGISTER}" = true ]; then
    available=$(function_exists "${PACING_FUNCTION}") || die "cannot check for ${PACING_FUNCTION}, retrying after a restart"
    if [ "${available}" != t ]; then
        log "unavailable: this HAF has no ${PACING_FUNCTION}, not registering any context"
        REGISTER=false
        [ "${PG_SWITCH}" = on ] || exit 0
    fi
fi
if [ "${PG_SWITCH}" = on ]; then
    log "switching ${PG_NAMES[*]} between their massive-sync and live values"
fi

# The processing_blocks column of hive.massive_sync_contexts() comes with the hived that
# does not pace a context restoring its indexes (haf#589).
if [ "${REGISTER}" = true ]; then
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
fi

######### Register and switch #########

declare -A REGISTERED_ID=()
declare -A SKIPPED_ID=()
register_contexts() {
    local contexts name id multi_massive lead
    if ! contexts=$(query "SELECT name, id, ${MULTI_MASSIVE} FROM hafd.contexts WHERE name::text = ANY (${CONTEXT_ARRAY}) ORDER BY name"); then
        log "cannot read hafd.contexts, retrying in ${INTERVAL}s"
        return 0
    fi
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
}

while true; do
    [ "${REGISTER}" = false ] || register_contexts
    [ "${PG_SWITCH}" = off ] || switch_pg_settings
    sleep "${INTERVAL}"
done
