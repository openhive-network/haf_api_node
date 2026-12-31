#!/bin/sh
set -e

# Detect Docker gateway IPs (how host connections appear to the container)
DOCKER_GATEWAY_IP=$(ip route | grep default | awk '{print $3}')
export DOCKER_GATEWAY_IP
echo "Detected Docker gateway IP (IPv4): ${DOCKER_GATEWAY_IP}"

# Detect IPv6 gateway if available
DOCKER_GATEWAY_IP6=$(ip -6 route 2>/dev/null | grep default | awk '{print $3}' | head -1)
if [ -n "$DOCKER_GATEWAY_IP6" ]; then
    export DOCKER_GATEWAY_IP6
    echo "Detected Docker gateway IP (IPv6): ${DOCKER_GATEWAY_IP6}"
fi

# Detect the subnets of the stack's own Docker network, which Caddyfile.tmpl exempts
# from the per-client rate limit: the on-link routes, without IPv6 link-local. The
# gateway has to be in them: a container that calls the host's published port reaches
# Caddy from the gateway's address, not its own.
ON_LINK_ROUTES=$({ ip -4 route; ip -6 route 2>/dev/null || true; } \
    | awk '$1 != "default" && $2 == "dev" && $1 !~ /^fe80:/ {print $1, $3}')
DOCKER_NETWORK_SUBNETS=""
if [ "$(echo "$ON_LINK_ROUTES" | awk '{print $2}' | sort -u | wc -l)" -gt 1 ]; then
    # Nothing here tells which one is the stack's, and another may carry outside clients.
    echo "Caddy is on several networks: exempting none from the rate limit"
else
    DOCKER_NETWORK_SUBNETS=$(echo "$ON_LINK_ROUTES" | awk '{print $1}' | xargs)
    echo "Detected Docker network subnets: ${DOCKER_NETWORK_SUBNETS}"
fi
export DOCKER_NETWORK_SUBNETS

# Process the Caddyfile template
if [ -f /etc/caddy/Caddyfile.tmpl ]; then
    echo "Processing Caddyfile template..."
    gomplate -f /etc/caddy/Caddyfile.tmpl -o /etc/caddy/Caddyfile
    echo "Caddyfile generated"
fi

exec "$@"
