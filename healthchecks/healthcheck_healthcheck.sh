#! /bin/sh
# All agent-check listeners must be bound. A floor rather than an exact count, so an
# image that binds extra listeners (or a port bound v4 and v6 separately) stays healthy;
# when adding a port, add it to the list AND raise the number.
[ "$(netstat -tln | grep -cE ':(7001|7002|7003|7004|7005|7009|7011|7013|7014|7015|7016|7017)\b')" -ge 12 ] || exit 1

# The shed poller must be alive and publishing (file rewritten every poll;
# an mtime older than shed_level_max_age — SHED_LEVEL_MAX_AGE, or derived from
# SHED_POLL_INTERVAL — means the poller died: agent checks fail open to no
# shedding, but the container should be flagged unhealthy so someone notices)
. "$(dirname "$0")/checks/shed_functions.sh"
mtime=$(stat -c %Y "$SHED_LEVEL_FILE" 2>/dev/null) || exit 1
[ $(( $(date +%s) - mtime )) -le "$(shed_level_max_age)" ] || exit 1
exit 0
