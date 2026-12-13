#!/usr/bin/env python3
"""Check that every reverse_proxy in an adapted Caddy config hands its upstream the
client address Caddy determined, and nothing a caller sent.

    caddy adapt --config Caddyfile --adapter caddyfile | caddy_upstream_headers.py

Each `reverse_proxy` handler must set X-Forwarded-For and X-Real-IP to exactly
`{client_ip}` (the client_address snippet in caddy/Caddyfile.tmpl). Prints one line
per proxy and exits 1 if any falls short.
"""

from __future__ import annotations

import json
import sys
from collections.abc import Iterator
from typing import Any

CLIENT_IP = ("{client_ip}", "{http.vars.client_ip}")
HEADERS = ("X-Forwarded-For", "X-Real-IP")


def _reverse_proxies(node: object) -> Iterator[dict[str, Any]]:
    if isinstance(node, dict):
        if node.get("handler") == "reverse_proxy":
            yield node
        for value in node.values():
            yield from _reverse_proxies(value)
    elif isinstance(node, list):
        for value in node:
            yield from _reverse_proxies(value)


def _upstreams(proxy: dict[str, Any]) -> str:
    return " ".join(u.get("dial", "?") for u in proxy.get("upstreams", []))


def main() -> int:
    config = json.load(sys.stdin)
    proxies = list(_reverse_proxies(config))
    if not proxies:
        print("no reverse_proxy handler in the config")
        return 1
    failed = 0
    for proxy in proxies:
        # Caddy stores the field names in Go's canonical form (X-Real-Ip).
        set_headers = {
            name.lower(): values
            for name, values in proxy.get("headers", {}).get("request", {}).get("set", {}).items()
        }
        wrong = [
            f"{name}={set_headers.get(name.lower())!r}"
            for name in HEADERS
            if len(set_headers.get(name.lower(), [])) != 1
            or set_headers[name.lower()][0] not in CLIENT_IP
        ]
        status = "FAIL" if wrong else "ok"
        failed += bool(wrong)
        print(f"{status} reverse_proxy {_upstreams(proxy)}" + (f": {', '.join(wrong)}" if wrong else ""))
    print(f"{len(proxies) - failed}/{len(proxies)} reverse_proxy handlers send the client address")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
