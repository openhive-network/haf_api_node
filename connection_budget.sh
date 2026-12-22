# shellcheck shell=bash
# connection_budget.sh - Whether the PostgREST pools, pgbouncer and max_connections fit together
#
# Sourced by memory_plan.sh, after postgresql_memory.sh (for pg_setting).  Every PostgREST pool
# reaches PostgreSQL through pgbouncer: default_pool_size limits each app's user, and
# max_db_connections the sum over all of them, which counts against max_connections next to the
# direct connections connections.conf budgets.

# PostgREST pools: the .env variable, the compose file's default, and the profiles that start the
# postgrest (any one of them does).  Keep these in step with the *.yaml files.
_CB_POOLS="HIVEMIND_PGRST_DB_POOL 60 apps hivemind
HAFAH_PGRST_DB_POOL 48 apps hafah hafbe
BALANCE_TRACKER_PGRST_DB_POOL 6 apps balance-tracker-standalone hafbe
BLOCK_EXPLORER_PGRST_DB_POOL 6 apps hafbe
REPUTATION_TRACKER_PGRST_DB_POOL 6 apps hivemind reputation-tracker hafbe
HIVESENSE_PGRST_DB_POOL 6 apps hivesense
NFT_TRACKER_PGRST_DB_POOL 8 apps nft-tracker
HAF_STATS_PGRST_DB_POOL 8 haf-stats
HAF_FYP_PGRST_DB_POOL 8 haf-fyp
PROXY_WHITELIST_PGRST_DB_POOL 6 proxy-whitelist"
# pgbouncer.yaml's defaults
_CB_DEFAULT_POOL_SIZE=64
_CB_MAX_DB_CONNECTIONS=150

# _cb_profile_enabled PROFILES NAME...: whether COMPOSE_PROFILES (comma-separated, * = all)
# enables any NAME
_cb_profile_enabled() {
    local profiles=",$1," name
    shift
    [[ $profiles == *",*,"* ]] && return 0
    for name in "$@"; do
        [[ $profiles == *",$name,"* ]] && return 0
    done
    return 1
}

# _cb_setting NAME DEFAULT ENV_FILE prints NAME as compose gets it (see pg_setting), or DEFAULT;
# fails, saying so on stderr, when that is not a whole number
_cb_setting() {
    local value
    value=$(pg_setting "$1" "$3")
    value=${value:-$2}
    if [[ ! $value =~ ^[0-9]+$ ]]; then
        echo "$1 is not a whole number: $value" >&2
        return 1
    fi
    echo "$value"
}

# _cb_conf_max_connections CONF prints the last max_connections CONF sets
_cb_conf_max_connections() {
    sed -nE 's/^[[:space:]]*max_connections[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "$1" | tail -n 1
}

# _cb_conf_direct_peak CONF prints the peak direct connections of CONF's budget table: its total
# peak (the line after the "----" rule) minus the pgbouncer row's
_cb_conf_direct_peak() {
    awk '
        /^#[[:space:]]+pgbouncer / { pgbouncer = $NF }
        rule && /^#[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]*$/ { total = $NF; rule = 0 }
        /^#[[:space:]]+-+[[:space:]]+-+[[:space:]]*$/ { rule = 1 }
        END { if (total != "" && pgbouncer != "") print total - pgbouncer }
    ' "$1"
}

# connection_budget_check ENV_FILE CONNECTIONS_CONF prints the connection budget, a "NOTE: ..."
# line when the enabled PostgREST pools add up to more than max_db_connections (an overcommit:
# pgbouncer queues only when every pool runs full at once), and one "WARNING: ..." line for each
# part that does not fit: default_pool_size is below the largest pool, or max_db_connections plus
# the budget's direct connections at peak exceed max_connections.  Returns 1 when it warned, or
# when a setting is not a whole number (said on stderr); a note alone returns 0.
# Pool sizes come from ENV_FILE and the environment only: a pool set in compose.override.yml or
# another compose file counts at its default.
# max_connections is connections.conf's: a later haf_postgresql_conf.d file that overrides it is
# not read.
connection_budget_check() {
    local env_file=$1 conf=$2 profiles var default names pool total=0 largest=0 largest_var=
    local enabled=() pool_size max_db max_connections direct rc=0
    profiles=$(pg_setting COMPOSE_PROFILES "$env_file")
    while read -r var default names; do
        # shellcheck disable=SC2086 # names is a word list
        _cb_profile_enabled "$profiles" $names || continue
        pool=$(_cb_setting "$var" "$default" "$env_file") || return 1
        enabled+=("${var%_PGRST_DB_POOL}=$pool")
        total=$((total + pool))
        if [[ $pool -gt $largest ]]; then largest=$pool largest_var=$var; fi
    done <<< "$_CB_POOLS"
    pool_size=$(_cb_setting PGBOUNCER_DEFAULT_POOL_SIZE "$_CB_DEFAULT_POOL_SIZE" "$env_file") || return 1
    max_db=$(_cb_setting PGBOUNCER_MAX_DB_CONNECTIONS "$_CB_MAX_DB_CONNECTIONS" "$env_file") || return 1
    max_connections=$(_cb_conf_max_connections "$conf")
    direct=$(_cb_conf_direct_peak "$conf")

    echo "  PostgREST pools        $total (${enabled[*]:-none}; profiles: ${profiles:-none})"
    echo "  pgbouncer              default_pool_size $pool_size, max_db_connections $max_db"
    echo "  max_connections        ${max_connections:-unknown} (${conf##*/}: max_db_connections + ${direct:-?} direct at peak)"

    if [[ $total -gt $max_db ]]; then
        echo "NOTE: the PostgREST pools add up to $total, $((total - max_db)) more than PGBOUNCER_MAX_DB_CONNECTIONS ($max_db): their queries queue in pgbouncer only when every pool runs full at once.  To remove the overcommit, raise PGBOUNCER_MAX_DB_CONNECTIONS and max_connections together (the budget in connections.conf), or lower an optional app's *_PGRST_DB_POOL in .env"
    fi
    if [[ $pool_size -lt $largest ]]; then
        echo "WARNING: PGBOUNCER_DEFAULT_POOL_SIZE ($pool_size) is below $largest_var ($largest): that pool cannot run full"
        rc=1
    fi
    if [[ -z $max_connections || -z $direct ]]; then
        echo "WARNING: could not read max_connections and the direct-connection budget from $conf"
        rc=1
    elif [[ $((max_db + direct)) -gt $max_connections ]]; then
        echo "WARNING: PGBOUNCER_MAX_DB_CONNECTIONS ($max_db) plus the $direct direct connections at peak exceed max_connections ($max_connections): raise max_connections"
        rc=1
    fi
    return $rc
}
