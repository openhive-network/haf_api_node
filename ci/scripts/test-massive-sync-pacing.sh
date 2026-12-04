#!/usr/bin/env bash
#
# Test haf/massive_sync_pacing.sh (the haf-massive-sync-pacing service) against a PostgreSQL
# holding a stand-in HAF: a hive_fork_manager extension, hafd.contexts and, once added, a
# hive.app_set_massive_sync_pacing that records its calls.
# Checks: HAF_MASSIVE_SYNC_PACING=off exits 0 and registers nothing; a bad context name exits 1;
# the script waits while the extension is missing; a HAF without the function exits 0 logging
# that pacing is unavailable; with the function, each listed context is registered once with
# the configured lead, again after it is recreated (a reinstall), a context created later is
# registered and an unlisted one never is.  Also checks that haf_base.yaml's service runs it.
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

[ "$(pacing 5 HAF_MASSIVE_SYNC_PACING=off)" = 0 ] || { cat "$WORK/log"; fail "off did not exit 0"; }
expect_log "HAF_MASSIVE_SYNC_PACING=off, not registering" "off"
echo "ok    HAF_MASSIVE_SYNC_PACING=off exits 0 without registering"

[ "$(pacing 5 "HAF_MASSIVE_SYNC_PACING_CONTEXTS=haf_stats,x');--")" = 1 ] || { cat "$WORK/log"; fail "a bad context name did not exit 1"; }
expect_log "is not a context name" "bad context name"
echo "ok    a bad context name exits 1"

######### HAF without pacing #########

[ "$(pacing 3)" = 124 ] || { cat "$WORK/log"; fail "did not wait for the hive_fork_manager extension"; }
echo "ok    waits while hive_fork_manager is not installed"

sql "CREATE EXTENSION hive_fork_manager;
     CREATE SCHEMA hafd; CREATE SCHEMA hive;
     CREATE DOMAIN hafd.context_name AS text;
     CREATE TABLE hafd.contexts (id serial PRIMARY KEY, name hafd.context_name UNIQUE);
     INSERT INTO hafd.contexts (name) VALUES ('haf_stats'), ('other_app');"

[ "$(pacing 10)" = 0 ] || { cat "$WORK/log"; fail "a HAF without the pacing function did not exit 0"; }
expect_log "unavailable: this HAF has no hive.app_set_massive_sync_pacing" "no pacing function"
echo "ok    a HAF without the pacing function exits 0, logging that pacing is unavailable"

######### Registering #########

sql "CREATE TABLE pacing_calls (context text, max_lead integer, context_id integer);
     CREATE FUNCTION hive.app_set_massive_sync_pacing(_context hafd.context_name, _max_lead_blocks integer)
     RETURNS void LANGUAGE sql AS
     \$\$ INSERT INTO pacing_calls SELECT _context, _max_lead_blocks, id FROM hafd.contexts WHERE name = _context \$\$;"

(
  sleep 3
  sql "INSERT INTO hafd.contexts (name) VALUES ('hivemind_app');
       DELETE FROM hafd.contexts WHERE name = 'haf_stats';
       INSERT INTO hafd.contexts (name) VALUES ('haf_stats');"
) &
[ "$(pacing 7 HAF_MASSIVE_SYNC_PACING_LEAD=500)" = 124 ] || { cat "$WORK/log"; fail "registering did not keep running"; }
wait

calls=$(sql "SELECT string_agg(context || ':' || max_lead, ',' ORDER BY context, context_id) FROM pacing_calls")
[ "$calls" = "haf_stats:500,haf_stats:500,hivemind_app:500" ] ||
  { cat "$WORK/log"; fail "registrations were '$calls', not haf_stats twice and hivemind_app once at 500"; }
expect_log "registered hivemind_app (context id" "hivemind_app"
echo "ok    registers each listed context once, again after a reinstall, and no unlisted one"
