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
    -e HAF_MASSIVE_SYNC_PACING_INTERVAL=1 "${args[@]}" \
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
echo "ok    a bad context name or lead exits 1"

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
