#!/usr/bin/env bash
#
# Test haf/massive_sync_pacing.sh (the haf-massive-sync-pacing service) against a PostgreSQL
# holding a stand-in HAF: a hive_fork_manager extension, hafd.contexts and, added step by step,
# a hive.app_set_massive_sync_pacing that records its calls, the processing_blocks column of
# hive.massive_sync_contexts() (haf#589) and hive.app_clear_massive_sync_pacing.
# Checks: a bad context name or lead exits 1; the script waits while the extension is missing,
# logging the wait and its reason; a HAF without the functions exits 0 with
# HAF_MASSIVE_SYNC_PACING on (logging that pacing is unavailable) and off; with the function,
# each listed context is registered once at its own context:lead or the default lead, again
# after it is recreated (a reinstall), a context created later is registered and an unlisted
# one never is; without processing_blocks a context with two massive stages (hivemind) is not
# registered, with it it is; off clears every listed context's registration and no other.
# The PostgreSQL settings switch (off in the steps above): a bad value (io_workers outside
# 1..32 among them) exits 1; while HAF is not live or a listed context with stages is not live
# the massive-sync values (io_workers=12 among them) are set in postgresql.auto.conf and
# loaded (an empty value is left out), also with pacing off; once HAF and every such context
# are live they are reset and io_workers is back at its live value; a start against a live node resets a
# leftover and no unmanaged ALTER SYSTEM setting; HAF_MASSIVE_SYNC_PG_SETTINGS=off sets
# nothing while in massive sync and resets a leftover.  A parameter configured (in a file
# other than postgresql.auto.conf) better than its massive-sync value keeps it, larger
# (max_wal_size=192GB) and smaller (bgwriter_delay=20ms against 50ms) alike, with no postgresql.auto.conf
# entry and a log line naming both values; a leftover of a stop mid-sync is reset to that
# configured value; a leftover larger than the massive-sync value over the stock configuration
# does not count as configured; each change is logged with its old and new value.
# Also checks that haf_base.yaml's service runs it.
# Needs a docker daemon; skips (exit 0) with the reason when there is none.

set -euo pipefail

REPO_DIR=$(cd "$(dirname "$0")/../.." && pwd)
POSTGRES_IMAGE=${POSTGRES_IMAGE:-postgres:18}

skip() {
  echo "SKIP massive-sync-pacing: $*"
  exit 0
}

fail() {
  echo "FAIL: $*"
  exit 1
}

if ! grep -q 'source: ./haf/massive_sync_pacing.sh$' "$REPO_DIR/haf_base.yaml" ||
  ! grep -q 'haf-massive-sync-pacing-1\.' "$REPO_DIR/haf_base.yaml"; then
  fail "haf_base.yaml's haf-massive-sync-pacing does not run haf/massive_sync_pacing.sh or has no pg_hba row"
fi
echo "ok    haf-massive-sync-pacing runs haf/massive_sync_pacing.sh"

command -v docker >/dev/null || skip "docker is not installed"
docker info >/dev/null 2>&1 || skip "no docker daemon"

NAME=massive-sync-pacing-check-$$
WORK=$(mktemp -d)

cleanup() {
  docker rm -f "$NAME" "$NAME-pacing" >/dev/null 2>&1 || true
  docker network rm "$NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

sql() {
  docker exec "$NAME" psql -U postgres -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"
}

# Runs the script in its own container for at most $1 seconds (not in the database's, whose
# postmaster restarts when a stray child it reaps was killed); output to $WORK/log.  Copied,
# not mounted: the docker daemon may not see this host's files.  Prints the exit code.
pacing() {
  local seconds=$1; shift
  local args=()
  for kv in "$@"; do args+=(-e "$kv"); done
  docker create --name "$NAME-pacing" --network "$NAME" --init \
    -e PGHOST="$NAME" -e PGUSER=postgres -e PGDATABASE=postgres \
    -e HAF_MASSIVE_SYNC_PACING_INTERVAL=1 -e HAF_MASSIVE_SYNC_PG_SETTINGS=off "${args[@]}" \
    --entrypoint timeout "$POSTGRES_IMAGE" "$seconds" bash /massive_sync_pacing.sh >/dev/null
  docker cp "$REPO_DIR/haf/massive_sync_pacing.sh" "$NAME-pacing:/massive_sync_pacing.sh" >/dev/null
  set +e
  docker start -a "$NAME-pacing" > "$WORK/log" 2>&1
  docker wait "$NAME-pacing"
  set -e
  docker rm "$NAME-pacing" >/dev/null
}

expect_log() {
  grep -q -- "$1" "$WORK/log" || { cat "$WORK/log"; fail "$2: log has no '$1'"; }
}

######### Database #########

docker network create "$NAME" >/dev/null
docker run -d --name "$NAME" --network "$NAME" -e POSTGRES_HOST_AUTH_METHOD=trust "$POSTGRES_IMAGE" >/dev/null
for _ in $(seq 60); do
  docker exec "$NAME" pg_isready -U postgres -h localhost >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$NAME" sh -c '
  dir=$(pg_config --sharedir)/extension
  printf "default_version = '"'"'1.0'"'"'\nrelocatable = false\n" > "$dir/hive_fork_manager.control"
  : > "$dir/hive_fork_manager--1.0.sql"'

######### Configuration #########

[ "$(pacing 5 "HAF_MASSIVE_SYNC_PACING_CONTEXTS=haf_stats,x');--")" = 1 ] || { cat "$WORK/log"; fail "a bad context name did not exit 1"; }
expect_log "is not a context name" "bad context name"
[ "$(pacing 5 "HAF_MASSIVE_SYNC_PACING_CONTEXTS=haf_stats:0,hivemind_app")" = 1 ] || { cat "$WORK/log"; fail "a bad lead did not exit 1"; }
expect_log "the max lead of 'haf_stats:0' must be a positive integer" "bad lead"
[ "$(pacing 5 "HAF_MASSIVE_SYNC_PG_BGWRITER_DELAY=10ms';--")" = 1 ] || { cat "$WORK/log"; fail "a bad setting value did not exit 1"; }
expect_log "HAF_MASSIVE_SYNC_PG_BGWRITER_DELAY must match" "bad setting value"
for workers in 0 33; do
  [ "$(pacing 5 "HAF_MASSIVE_SYNC_PG_IO_WORKERS=$workers")" = 1 ] || { cat "$WORK/log"; fail "io_workers $workers did not exit 1"; }
  expect_log "HAF_MASSIVE_SYNC_PG_IO_WORKERS must match .*, not '$workers'" "io_workers $workers"
done
echo "ok    a bad context name, lead or setting value exits 1"

######### HAF without pacing #########

[ "$(pacing 23)" = 124 ] || { cat "$WORK/log"; fail "did not wait for the hive_fork_manager extension"; }
expect_log "waiting for HAF's database" "wait start"
expect_log "still waiting for HAF after 20 tries: the hive_fork_manager extension is not installed yet" "wait progress"
echo "ok    waits while hive_fork_manager is not installed, logging the wait and its reason"

sql "CREATE EXTENSION hive_fork_manager;
     CREATE SCHEMA hafd; CREATE SCHEMA hive;
     CREATE DOMAIN hafd.context_name AS text;
     CREATE TYPE hafd.application_stage AS (name text, min_head_block_distance integer, blocks_limit_in_group integer, processing_alarm_threshold interval);
     CREATE TABLE hafd.contexts (id serial PRIMARY KEY, name hafd.context_name UNIQUE, stages hafd.application_stage[], massive_sync_max_lead integer);
     INSERT INTO hafd.contexts (name, stages) VALUES
       ('haf_stats', ARRAY[('MASSIVE', 101, 10000, '1 h'), ('live', 0, 1, '3 s')]::hafd.application_stage[]),
       ('hivemind_app', ARRAY[('MASSIVE_WITHOUT_INDEXES', 2000000, 1000, '1 h'), ('MASSIVE_WITH_INDEXES', 101, 1000, '1 h'), ('live', 0, 1, '3 s')]::hafd.application_stage[]),
       ('other_app', NULL);"

[ "$(pacing 10)" = 0 ] || { cat "$WORK/log"; fail "a HAF without the pacing function did not exit 0"; }
expect_log "unavailable: this HAF has no hive.app_set_massive_sync_pacing" "no pacing function"
[ "$(pacing 10 HAF_MASSIVE_SYNC_PACING=off)" = 0 ] || { cat "$WORK/log"; fail "off on a HAF without the clear function did not exit 0"; }
expect_log "has no hive.app_clear_massive_sync_pacing(hafd.context_name), so no context can be registered" "off without clear function"
echo "ok    a HAF without the pacing functions exits 0, on (logging that pacing is unavailable) and off"

######### Registering #########

sql "CREATE TABLE pacing_calls (context text, max_lead integer, context_id integer);
     CREATE FUNCTION hive.app_set_massive_sync_pacing(_context hafd.context_name, _max_lead_blocks integer)
     RETURNS void LANGUAGE sql AS
     \$\$ INSERT INTO pacing_calls SELECT _context, _max_lead_blocks, id FROM hafd.contexts WHERE name = _context;
        UPDATE hafd.contexts SET massive_sync_max_lead = NULLIF(_max_lead_blocks, 0) WHERE name = _context \$\$;"

CONTEXTS=HAF_MASSIVE_SYNC_PACING_CONTEXTS=haf_stats:2000000,hivemind_app,btracker_app
(
  sleep 3
  sql "INSERT INTO hafd.contexts (name) VALUES ('btracker_app');
       DELETE FROM hafd.contexts WHERE name = 'haf_stats';
       INSERT INTO hafd.contexts (name) VALUES ('haf_stats');"
) &
[ "$(pacing 7 HAF_MASSIVE_SYNC_PACING_LEAD=500 "$CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "registering did not keep running"; }
wait

calls=$(sql "SELECT string_agg(context || ':' || max_lead, ',' ORDER BY context, context_id) FROM pacing_calls")
[ "$calls" = "btracker_app:500,haf_stats:2000000,haf_stats:2000000" ] ||
  { cat "$WORK/log"; fail "registrations were '$calls', not btracker_app at 500 and haf_stats twice at 2000000"; }
expect_log "registered btracker_app (context id" "btracker_app"
expect_log "not registering hivemind_app (context id .*): it has more than one massive stage" "hivemind_app without processing_blocks"
echo "ok    registers each listed context once at its own lead, again after a reinstall, and no unlisted one"
echo "ok    without processing_blocks, a context with two massive stages is not registered, with a log line"

sql "CREATE FUNCTION hive.massive_sync_contexts()
     RETURNS TABLE (name text, current_block_num integer, max_lead_blocks integer, head_block integer,
                    available_block integer, stage text, processing_blocks boolean)
     LANGUAGE sql AS \$\$ SELECT NULL::text, 0, 0, 0, 0, NULL::text, true WHERE false \$\$;
     TRUNCATE pacing_calls;"
[ "$(pacing 4 HAF_MASSIVE_SYNC_PACING_LEAD=500 "$CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "registering did not keep running"; }
calls=$(sql "SELECT string_agg(context || ':' || max_lead, ',' ORDER BY context) FROM pacing_calls")
[ "$calls" = "btracker_app:500,haf_stats:2000000,hivemind_app:500" ] ||
  { cat "$WORK/log"; fail "registrations with processing_blocks were '$calls', not hivemind_app at the default lead with the others"; }
echo "ok    with processing_blocks, hivemind_app is registered at the default lead"

######### Off #########

sql "UPDATE hafd.contexts SET massive_sync_max_lead = 300 WHERE name = 'other_app';
     CREATE FUNCTION hive.app_clear_massive_sync_pacing(_context hafd.context_name)
     RETURNS void LANGUAGE sql AS \$\$ SELECT hive.app_set_massive_sync_pacing(_context, NULL) \$\$;"
[ "$(pacing 10 HAF_MASSIVE_SYNC_PACING=off "$CONTEXTS,hafbe_app")" = 0 ] || { cat "$WORK/log"; fail "off did not exit 0"; }
expect_log "HAF_MASSIVE_SYNC_PACING=off: cleared the registration of hivemind_app" "off"
registered=$(sql "SELECT string_agg(name || ':' || massive_sync_max_lead, ',' ORDER BY name) FROM hafd.contexts WHERE massive_sync_max_lead IS NOT NULL")
[ "$registered" = "other_app:300" ] || { cat "$WORK/log"; fail "after off the registered contexts were '$registered', not only the unlisted other_app"; }
echo "ok    HAF_MASSIVE_SYNC_PACING=off clears every listed context's registration, exits 0, and leaves unlisted ones"

######### PostgreSQL settings #########

# The managed parameters postgresql.auto.conf holds, as name=value.
auto_conf() {
  sql "SELECT COALESCE(string_agg(name || '=' || setting, ',' ORDER BY name), '') FROM pg_file_settings
       WHERE sourcefile LIKE '%/postgresql.auto.conf'
         AND name IN ('bgwriter_delay', 'bgwriter_lru_maxpages', 'bgwriter_lru_multiplier', 'max_wal_size',
                      'checkpoint_timeout', 'checkpoint_completion_target', 'io_workers')"
}

io_workers() {
  sql "SHOW io_workers"
}

SYNC_VALUES="bgwriter_delay=10ms,bgwriter_lru_maxpages=10000,bgwriter_lru_multiplier=10,io_workers=12,max_wal_size=64GB"
PG_ON=HAF_MASSIVE_SYNC_PG_SETTINGS=on
PG_CONTEXTS=HAF_MASSIVE_SYNC_PACING_CONTEXTS=haf_stats,hivemind_app,btracker_app

sql "CREATE TYPE hafd.application_loop_state AS (current_stage hafd.application_stage);
     ALTER TABLE hafd.contexts ADD COLUMN loop hafd.application_loop_state;
     UPDATE hafd.contexts SET stages = ARRAY[('MASSIVE', 101, 10000, '1 h'), ('live', 0, 1, '3 s')]::hafd.application_stage[]
       WHERE name = 'haf_stats';
     CREATE TABLE instance_ready (ready boolean); INSERT INTO instance_ready VALUES (false);
     CREATE FUNCTION hive.is_instance_ready() RETURNS boolean LANGUAGE sql AS \$\$ SELECT ready FROM instance_ready \$\$;"

LIVE_IO_WORKERS=$(io_workers)
[ "$LIVE_IO_WORKERS" != 12 ] || fail "the stand-in's live io_workers is already 12"

# Massive sync: HAF not live, haf_stats and hivemind_app before their first stage (btracker_app
# has no stages and does not count).
[ "$(pacing 3 HAF_MASSIVE_SYNC_PACING=off "$PG_ON" "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "switching the settings with pacing off did not keep running"; }
[ "$(auto_conf)" = "$SYNC_VALUES" ] || { cat "$WORK/log"; fail "in massive sync postgresql.auto.conf held '$(auto_conf)', not $SYNC_VALUES"; }
for change in "bgwriter_delay 200ms -> 10ms" "bgwriter_lru_maxpages 100 -> 10000" "bgwriter_lru_multiplier 2 -> 10" \
  "max_wal_size 1GB -> 64GB" "io_workers $LIVE_IO_WORKERS -> 12"; do
  expect_log "massive sync, HAF not live, not live: haf_stats,hivemind_app: $change\$" "sync"
done
loaded=$(sql "SELECT string_agg(name || '=' || setting || COALESCE(unit, ''), ',' ORDER BY name) FROM pg_settings
              WHERE name IN ('bgwriter_delay', 'bgwriter_lru_maxpages', 'bgwriter_lru_multiplier', 'io_workers')")
[ "$loaded" = "bgwriter_delay=10ms,bgwriter_lru_maxpages=10000,bgwriter_lru_multiplier=10,io_workers=12" ] ||
  { cat "$WORK/log"; fail "the massive-sync values were not loaded: pg_settings has '$loaded'"; }
echo "ok    while HAF or a listed context is in massive sync the values are set and loaded, also with pacing off"

# HAF and haf_stats live, hivemind_app still in massive sync until it turns live mid-run.
sql "UPDATE instance_ready SET ready = true;
     UPDATE hafd.contexts SET loop = ROW(('live', 0, 1, '3 s')::hafd.application_stage) WHERE name = 'haf_stats';"
(
  sleep 3
  sql "UPDATE hafd.contexts SET loop = ROW(('live', 0, 1, '3 s')::hafd.application_stage) WHERE name = 'hivemind_app';"
) &
[ "$(pacing 6 HAF_MASSIVE_SYNC_PACING=off "$PG_ON" "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "switching the settings did not keep running"; }
wait
expect_log "massive sync, not live: hivemind_app: max_wal_size" "sync with HAF live"
expect_log "HAF and every listed context are live: reset bgwriter_delay bgwriter_lru_maxpages bgwriter_lru_multiplier io_workers max_wal_size to the values of haf_postgresql_conf.d" "live"
[ -z "$(auto_conf)" ] || { cat "$WORK/log"; fail "once live postgresql.auto.conf still held '$(auto_conf)'"; }
[ "$(io_workers)" = "$LIVE_IO_WORKERS" ] || { cat "$WORK/log"; fail "once live io_workers was $(io_workers), not the live $LIVE_IO_WORKERS"; }
echo "ok    once HAF and every listed context are live the values are reset, io_workers to its live value"

sql "ALTER SYSTEM SET bgwriter_delay = '10ms'" >/dev/null
sql "ALTER SYSTEM SET work_mem = '65MB'" >/dev/null
[ "$(pacing 3 HAF_MASSIVE_SYNC_PACING=off "$PG_ON" "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "a start against a live node did not keep running"; }
expect_log "HAF and every listed context are live: reset bgwriter_delay to" "leftover"
[ -z "$(auto_conf)" ] || { cat "$WORK/log"; fail "a start against a live node left '$(auto_conf)'"; }
[ "$(sql "SELECT setting FROM pg_file_settings WHERE sourcefile LIKE '%/postgresql.auto.conf' AND name = 'work_mem'")" = 65MB ] ||
  { cat "$WORK/log"; fail "a start against a live node reset the unmanaged work_mem"; }
echo "ok    a start against a live node resets a leftover massive-sync value and no other ALTER SYSTEM setting"

sql "UPDATE instance_ready SET ready = false" >/dev/null
sql "ALTER SYSTEM SET max_wal_size = '64GB'" >/dev/null
sql "ALTER SYSTEM SET io_workers = '12'" >/dev/null
[ "$(pacing 3 "HAF_MASSIVE_SYNC_PG_MAX_WAL_SIZE=" "HAF_MASSIVE_SYNC_PG_IO_WORKERS=" "$PG_ON" "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "switching the settings did not keep running"; }
[ "$(auto_conf)" = "bgwriter_delay=10ms,bgwriter_lru_maxpages=10000,bgwriter_lru_multiplier=10" ] ||
  { cat "$WORK/log"; fail "with an empty max_wal_size and io_workers postgresql.auto.conf held '$(auto_conf)'"; }
[ "$(io_workers)" = "$LIVE_IO_WORKERS" ] || { cat "$WORK/log"; fail "with an empty io_workers it was $(io_workers), not the live $LIVE_IO_WORKERS"; }
echo "ok    an empty value leaves its parameter out of the massive-sync values, io_workers at its live value"

[ "$(pacing 3 "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "pacing with the settings switch off did not keep running"; }
expect_log "HAF_MASSIVE_SYNC_PG_SETTINGS=off: reset bgwriter_delay bgwriter_lru_maxpages bgwriter_lru_multiplier" "off with leftovers"
[ -z "$(auto_conf)" ] || { cat "$WORK/log"; fail "HAF_MASSIVE_SYNC_PG_SETTINGS=off in massive sync left '$(auto_conf)'"; }
echo "ok    HAF_MASSIVE_SYNC_PG_SETTINGS=off sets nothing during a massive sync and resets a leftover"

######### Configured better than the massive-sync values #########

docker exec "$NAME" sh -c 'printf "max_wal_size = 192GB\nbgwriter_delay = 20ms\n" > "$PGDATA/zz-replay.conf"
  echo "include_if_exists = '"'"'zz-replay.conf'"'"'" >> "$PGDATA/postgresql.conf"'
sql "SELECT pg_reload_conf()" >/dev/null
KEPT_VALUES="bgwriter_lru_maxpages=10000,bgwriter_lru_multiplier=10,io_workers=12"

[ "$(pacing 3 HAF_MASSIVE_SYNC_PG_BGWRITER_DELAY=50ms "$PG_ON" "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "switching the settings did not keep running"; }
[ "$(auto_conf)" = "$KEPT_VALUES" ] || { cat "$WORK/log"; fail "configured better, postgresql.auto.conf held '$(auto_conf)', not $KEPT_VALUES"; }
[ "$(sql "SHOW max_wal_size")" = 192GB ] || { cat "$WORK/log"; fail "configured at 192GB, max_wal_size was $(sql "SHOW max_wal_size")"; }
[ "$(sql "SHOW bgwriter_delay")" = 20ms ] || { cat "$WORK/log"; fail "configured at 20ms, bgwriter_delay was $(sql "SHOW bgwriter_delay")"; }
expect_log "max_wal_size kept at 192GB (configured larger than 64GB, in .*/zz-replay.conf)" "max_wal_size configured larger"
expect_log "bgwriter_delay kept at 20ms (configured smaller than 50ms, in .*/zz-replay.conf)" "bgwriter_delay configured smaller"
expect_log "bgwriter_lru_maxpages 100 -> 10000" "a change next to a kept value"
echo "ok    a parameter configured better than its massive-sync value keeps it, with no postgresql.auto.conf entry"

sql "ALTER SYSTEM SET max_wal_size = '64GB'" >/dev/null
sql "SELECT pg_reload_conf()" >/dev/null
[ "$(pacing 3 "$PG_ON" "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "switching the settings did not keep running"; }
[ "$(auto_conf)" = "bgwriter_delay=10ms,$KEPT_VALUES" ] || { cat "$WORK/log"; fail "over a leftover 64GB postgresql.auto.conf held '$(auto_conf)', not bgwriter_delay=10ms,$KEPT_VALUES"; }
[ "$(sql "SHOW max_wal_size")" = 192GB ] || { cat "$WORK/log"; fail "over a leftover 64GB, max_wal_size was $(sql "SHOW max_wal_size")"; }
expect_log "max_wal_size 64GB -> 192GB (postgresql.auto.conf's value reset)" "leftover under the configured value"
expect_log "bgwriter_delay 20ms -> 10ms$" "massive-sync value better than the configured one"
echo "ok    a leftover massive-sync value below the configured one is reset to it"

docker exec "$NAME" sh -c ': > "$PGDATA/zz-replay.conf"'
sql "ALTER SYSTEM SET max_wal_size = '256GB'" >/dev/null
sql "SELECT pg_reload_conf()" >/dev/null
[ "$(pacing 3 "$PG_ON" "$PG_CONTEXTS")" = 124 ] || { cat "$WORK/log"; fail "switching the settings did not keep running"; }
[ "$(auto_conf)" = "$SYNC_VALUES" ] || { cat "$WORK/log"; fail "over a leftover 256GB postgresql.auto.conf held '$(auto_conf)', not $SYNC_VALUES"; }
expect_log "max_wal_size 256GB -> 64GB$" "leftover above the stock value"
echo "ok    a leftover in postgresql.auto.conf does not count as configured"
