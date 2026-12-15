#!/usr/bin/env bash
#
# Test the shed-level staleness limit shared by healthchecks/healthcheck_healthcheck.sh (the
# haproxy-healthchecks container's Docker healthcheck) and shed_level() in
# healthchecks/checks/shed_functions.sh, against a temporary SHED_LEVEL_FILE aged with touch -d.
# Checks: unset SHED_LEVEL_MAX_AGE follows SHED_POLL_INTERVAL as max(30, 2 * interval + 20)
# (30 at the default 5, 7220 at 3600, 260 at 120) for both the healthcheck and shed_level; an
# explicit SHED_LEVEL_MAX_AGE wins whatever the interval; a missing file fails the healthcheck and
# reads as 0; the port check still fails the healthcheck with a fresh file. Also checks that
# haproxy.yaml passes SHED_LEVEL_MAX_AGE to haproxy-healthchecks.
# netstat is stubbed on PATH, listing the agent-check ports or nothing.

set -euo pipefail

REPO_DIR=$(cd "$(dirname "$0")/../.." && pwd)
HEALTHCHECK="$REPO_DIR/healthchecks/healthcheck_healthcheck.sh"
FUNCTIONS="$REPO_DIR/healthchecks/checks/shed_functions.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

failures=0
fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}
ok() {
  echo "ok    $*"
}

mkdir -p "$WORK/ports-bound" "$WORK/ports-unbound"
cat > "$WORK/ports-bound/netstat" <<'STUB'
#!/bin/sh
for p in 7001 7002 7003 7004 7005 7009 7011 7013 7014 7015 7016 7017; do
  echo "tcp        0      0 0.0.0.0:$p            0.0.0.0:*               LISTEN"
done
STUB
printf '#!/bin/sh\n' > "$WORK/ports-unbound/netstat"
chmod +x "$WORK/ports-bound/netstat" "$WORK/ports-unbound/netstat"

LEVEL_FILE="$WORK/shed.level"

# publish LEVEL AGE_SECONDS — write the level file with an mtime AGE_SECONDS ago
publish() {
  echo "$1" > "$LEVEL_FILE"
  touch -d "@$(( $(date +%s) - $2 ))" "$LEVEL_FILE"
}

# healthcheck_rc [VAR=value...] — the healthcheck's exit code with the agent ports bound
healthcheck_rc() {
  local rc=0
  env -u SHED_LEVEL_MAX_AGE -u SHED_POLL_INTERVAL PATH="$WORK/ports-bound:$PATH" \
    SHED_LEVEL_FILE="$LEVEL_FILE" "$@" sh "$HEALTHCHECK" > /dev/null 2>&1 || rc=$?
  echo "$rc"
}

# read_level [VAR=value...] — what shed_level prints
read_level() {
  # shellcheck disable=SC2016 # $1 is expanded by the inner sh
  env -u SHED_LEVEL_MAX_AGE -u SHED_POLL_INTERVAL SHED_LEVEL_FILE="$LEVEL_FILE" "$@" \
    sh -c '. "$1"; shed_level' sh "$FUNCTIONS"
}

# expect DESCRIPTION LEVEL AGE HEALTHCHECK_RC SHED_LEVEL [VAR=value...]
expect() {
  local desc=$1 level=$2 age=$3 want_rc=$4 want_level=$5 rc got
  shift 5
  publish "$level" "$age"
  rc=$(healthcheck_rc "$@")
  got=$(read_level "$@")
  if [ "$rc" != "$want_rc" ]; then
    fail "$desc: healthcheck exit $rc, want $want_rc"
  elif [ "$got" != "$want_level" ]; then
    fail "$desc: shed_level printed '$got', want $want_level"
  else
    ok "$desc (healthcheck exit $rc, shed_level $got)"
  fi
}

# Ages stay a few seconds clear of each limit so a slow run can't cross it.
expect "default interval, 25s old" 1 25 0 1
expect "default interval, 35s old" 1 35 1 0
expect "SHED_POLL_INTERVAL= (empty) as default, 35s old" 1 35 1 0 SHED_POLL_INTERVAL= SHED_LEVEL_MAX_AGE=
expect "interval 5, 35s old" 1 35 1 0 SHED_POLL_INTERVAL=5
expect "interval 1 keeps the 30s floor, 25s old" 1 25 0 1 SHED_POLL_INTERVAL=1
expect "interval 3600, 3590s old (one interval)" 0 3590 0 0 SHED_POLL_INTERVAL=3600
expect "interval 3600, level 2 3590s old" 2 3590 0 2 SHED_POLL_INTERVAL=3600
expect "interval 3600, 7210s old" 1 7210 0 1 SHED_POLL_INTERVAL=3600
expect "interval 3600, 7230s old (past 7220)" 1 7230 1 0 SHED_POLL_INTERVAL=3600
expect "interval 3600 with empty SHED_LEVEL_MAX_AGE (compose default), 3590s old" 1 3590 0 1 SHED_POLL_INTERVAL=3600 SHED_LEVEL_MAX_AGE=
expect "interval 120, level 1 90s old" 1 90 0 1 SHED_POLL_INTERVAL=120 SHED_ARMED=true
expect "interval 120, 270s old (past 260)" 1 270 1 0 SHED_POLL_INTERVAL=120
expect "interval 60s (sleep suffix), 130s old" 1 130 0 1 SHED_POLL_INTERVAL=60s
expect "SHED_LEVEL_MAX_AGE=45 at interval 3600, 40s old" 1 40 0 1 SHED_POLL_INTERVAL=3600 SHED_LEVEL_MAX_AGE=45
expect "SHED_LEVEL_MAX_AGE=45 at interval 3600, 50s old" 1 50 1 0 SHED_POLL_INTERVAL=3600 SHED_LEVEL_MAX_AGE=45
expect "SHED_LEVEL_MAX_AGE=45 at default interval, 40s old" 1 40 0 1 SHED_LEVEL_MAX_AGE=45

rm -f "$LEVEL_FILE"
rc=$(healthcheck_rc SHED_POLL_INTERVAL=3600)
got=$(read_level SHED_POLL_INTERVAL=3600)
if [ "$rc" = 0 ] || [ "$got" != 0 ]; then
  fail "missing level file: healthcheck exit $rc (want non-zero), shed_level '$got' (want 0)"
else
  ok "missing level file fails the healthcheck and reads as 0"
fi

publish 0 0
rc=0
env -u SHED_LEVEL_MAX_AGE PATH="$WORK/ports-unbound:$PATH" SHED_LEVEL_FILE="$LEVEL_FILE" \
  sh "$HEALTHCHECK" > /dev/null 2>&1 || rc=$?
if [ "$rc" = 0 ]; then
  fail "unbound agent-check ports: healthcheck passed with a fresh level file"
else
  ok "unbound agent-check ports fail the healthcheck with a fresh level file"
fi

# shellcheck disable=SC2016 # the compose interpolation, matched literally
if grep -qF 'SHED_LEVEL_MAX_AGE: "${SHED_LEVEL_MAX_AGE:-}"' "$REPO_DIR/haproxy.yaml"; then
  ok "haproxy.yaml passes SHED_LEVEL_MAX_AGE"
else
  fail "haproxy.yaml does not pass SHED_LEVEL_MAX_AGE to haproxy-healthchecks"
fi

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all shed-level staleness checks passed"
