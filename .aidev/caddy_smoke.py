#!/usr/bin/env python3
"""Caddy smoke test: the rendered caddy/Caddyfile.tmpl, served by the real caddy
binary (with the plugins the project's caddy image builds in), routing requests to
stub upstreams.

    caddy_smoke.py OUT_DIR

Renders the template with .aidev/caddy-render.sh, points the upstreams it names
(denser-blog, denser-wallet, block-explorer-ui, varnish, swagger, the JSON-RPC
server) at stub HTTP servers on 127.0.0.1, starts `caddy run`, and checks each
route, including that responses of 1 KB or more are compressed and smaller ones are
not. Then does the same with `CADDY_COMPRESSION=off`, and checks nothing is compressed
(cases prefixed `compression off: `), and with the site-wide `compression.snippet`
that caddy/snippets/README.md used to recommend added, and checks every response is
still encoded exactly once (cases prefixed `compression.snippet: `).

Checks the client address upstreams receive: with the default CADDY_TRUSTED_PROXIES
(private_ranges, which trusts the test client) an X-Forwarded-For the client sends
reaches the upstream as the one X-Forwarded-For and X-Real-IP value; with a list that
excludes the loopback (cases prefixed `untrusted peer: `), and with it set empty to
trust no proxy (cases prefixed `no trusted proxies: `), the upstream gets only the
client's own address.

Checks the per-client rate limit's exemption of the stack's own Docker network, with a
low limit and requests sent from different loopback addresses, some of them named as
the stack's in DOCKER_NETWORK_SUBNETS (cases prefixed `rate limit: `), and that without
that variable every client is limited (`rate limit, no stack subnets: `). Checks the
subnets caddy/entrypoint.sh detects from a container's routes, with `ip` stubbed (cases
prefixed `entrypoint: `).

Then serves HTTPS with Caddy's internal CA (`tls internal`) for the CADDY_SITES forms
.env.example documents: HTTPS only (taken from PUBLIC_HOSTNAME), HTTP and HTTPS
mixed, and HTTP for any host. Checks the certificate's key type and which key
exchange groups a client offering only that one group can handshake with, by default
and with CADDY_TLS_KEY_TYPE=p256 and CADDY_TLS_CURVES empty, and that the routes give
the same results over HTTP and HTTPS. With an operator's `tls` directive in
snippets/tls.snippet, checks the running config still carries the key type and the
curve list. Writes OUT_DIR/caddy-smoke.xml (one junit case per check) and each
caddy's log to OUT_DIR/caddy-<variant>.log. Runs without a network: everything is
on the loopback.

Each stub answers with headers naming itself, the path it received and the
X-Forwarded-For and X-Real-IP lines it received, and a body
that depends only on the path: compressible JavaScript for `*.js`, HTML otherwise,
JSON for the API stubs (a few bytes of it for `/hafah-api/small`).
`/blog/precompressed.js` and `/hafah-api/precompressed` come back already
gzip-encoded, as an upstream that compresses its own responses would send them.

Every request is sent with a browser's `Accept-Encoding`, and every check decodes
the response by its `Content-Encoding` before comparing bodies, so a check holds
whether or not Caddy compresses. What each response was encoded with, and its
size on the wire, is printed and recorded in the case's system-out.
"""

from __future__ import annotations

import ctypes
import gzip
import http.client
import json
import os
import re
import shlex
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import zlib
from collections.abc import Callable
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from xml.sax.saxutils import escape, quoteattr

import zstandard

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CADDY_PORT = 18080
CADDY_TLS_PORT = 18443
CADDY_ADMIN = "127.0.0.1:18019"
# The template proxies POST / to http://drone:9000; the stub listens on the same port.
JSONRPC_PORT = 9000
ACCEPT_ENCODING = "zstd, br, gzip, deflate"
READY_TIMEOUT_S = 30

# Upstream host name in the template -> stub port (and the stub's name).
UPSTREAMS = {
    "denser-blog": 18101,
    "denser-wallet": 18102,
    "block-explorer-ui": 18103,
    "varnish": 18104,
    "swagger": 18105,
}

PRECOMPRESSED_PATHS = ("/blog/precompressed.js", "/hafah-api/precompressed")
REST_API = "/hafah-api/version"
# Below the template's `minimum_length 1024`.
SMALL_PATH = "/hafah-api/small"


def js_body(path: str) -> bytes:
    """About 200 KB of repetitive, compressible JavaScript, unique per path."""
    line = f"export function chunk_{zlib.crc32(path.encode()) % 100000}(a, b) {{ return a.map((x) => x + b); }} // {path}\n"
    return (line * (200_000 // len(line) + 1)).encode()


def html_body(stub: str, path: str) -> bytes:
    row = f'<div class="row"><span>{stub}</span><a href="{path}">{path}</a></div>\n'
    return f"<!doctype html><html><head><title>{stub}</title></head><body>\n{row * 300}</body></html>\n".encode()


def json_body(stub: str, path: str) -> bytes:
    return (
        f'{{"stub": "{stub}", "path": "{path}", "items": [{", ".join(['{"n": 1}'] * 2000)}]}}\n'
    ).encode()


def expected_response(stub: str, path: str) -> tuple[str, bytes]:
    """(content type, body) the stub `stub` answers `path` with, before any encoding."""
    clean = path.split("?", 1)[0]
    if clean == SMALL_PATH:
        return "application/json", f'{{"stub": "{stub}", "path": "{clean}"}}\n'.encode()
    if stub in ("varnish", "drone"):
        return "application/json", json_body(stub, clean)
    if clean.endswith(".js"):
        return "application/javascript; charset=utf-8", js_body(clean)
    return "text/html; charset=utf-8", html_body(stub, clean)


def make_stub(name: str) -> type[BaseHTTPRequestHandler]:
    class Stub(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _answer(self) -> None:
            length = int(self.headers.get("Content-Length") or 0)
            if length:
                self.rfile.read(length)
            content_type, body = expected_response(name, self.path)
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("X-Stub", name)
            self.send_header("X-Stub-Path", self.path)
            self.send_header(
                "X-Stub-Accept-Encoding", self.headers.get("Accept-Encoding", "")
            )
            # Every header line received, so a second line shows up as " | ".
            for field_name in ("X-Forwarded-For", "X-Real-IP"):
                self.send_header(
                    f"X-Stub-{field_name}",
                    " | ".join(self.headers.get_all(field_name) or []),
                )
            if self.path in PRECOMPRESSED_PATHS:
                body = gzip.compress(body)
                self.send_header("Content-Encoding", "gzip")
                self.send_header("Vary", "Accept-Encoding")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        do_GET = do_POST = do_HEAD = _answer

        def log_message(self, *args: object) -> None:
            pass

    return Stub


def start_stubs() -> list[ThreadingHTTPServer]:
    servers = []
    for name, port in [*UPSTREAMS.items(), ("drone", JSONRPC_PORT)]:
        server = ThreadingHTTPServer(("127.0.0.1", port), make_stub(name))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        servers.append(server)
    return servers


def point_upstreams_at_stubs(caddyfile: str) -> None:
    """Rewrite `http://<upstream>` in the rendered Caddyfile to the stub's loopback port."""
    with open(caddyfile, encoding="utf-8") as handle:
        text = handle.read()
    targets = [*UPSTREAMS.items(), (f"drone:{JSONRPC_PORT}", JSONRPC_PORT)]
    for name, port in targets:
        text, count = re.subn(
            rf"http://{re.escape(name)}(?=[\s{{])", f"http://127.0.0.1:{port}", text
        )
        if count == 0:
            raise RuntimeError(f"the rendered Caddyfile proxies to no http://{name}")
    with open(caddyfile, "w", encoding="utf-8") as handle:
        handle.write(text)


def caddy_env(xdg: str) -> dict[str, str]:
    """Caddy's environment for a variant; `xdg` holds its certificates and internal CA."""
    env = dict(os.environ)
    env.update(
        {
            "CADDY_SITES": f"http://localhost:{CADDY_PORT}",
            "CADDY_TLS_SELF_SIGNED": "false",
            "ADMIN_ENDPOINT_PROTOCOL": "https",
            "CADDY_ADMIN": CADDY_ADMIN,
            "XDG_DATA_HOME": os.path.join(xdg, "data"),
            "XDG_CONFIG_HOME": os.path.join(xdg, "config"),
        }
    )
    return env


@dataclass
class Target:
    """The address `request` sends to: Caddy's plain-HTTP or its HTTPS one."""

    scheme: str = "http"
    context: ssl.SSLContext | None = None


TARGET = Target()


@dataclass
class Response:
    status: int
    headers: dict[str, str]
    wire: bytes
    body: bytes = field(default=b"")
    # The address the request left from: the peer Caddy saw.
    peer: str = ""

    @property
    def encoding(self) -> str:
        return self.headers.get("content-encoding", "")


def decode(wire: bytes, content_encoding: str) -> bytes:
    """Undo Content-Encoding (applied in the order listed) like a browser would."""
    data = wire
    for coding in reversed(
        [c.strip() for c in content_encoding.split(",") if c.strip()]
    ):
        if coding == "gzip":
            data = gzip.decompress(data)
        elif coding == "zstd":
            data = zstandard.ZstdDecompressor().decompressobj().decompress(data)
        elif coding != "identity":
            raise AssertionError(f"cannot decode Content-Encoding {coding!r}")
    return data


def request(
    method: str,
    path: str,
    body: bytes | None = None,
    headers: dict[str, str] | None = None,
    source: str | None = None,
) -> Response:
    """Send a request to `TARGET`, from the loopback address `source` if given (HTTP only)."""
    if TARGET.scheme == "https":
        conn: http.client.HTTPConnection = http.client.HTTPSConnection(
            "localhost", CADDY_TLS_PORT, timeout=10, context=TARGET.context
        )
    else:
        conn = http.client.HTTPConnection(
            "localhost",
            CADDY_PORT,
            timeout=10,
            source_address=(source, 0) if source else None,
        )
    try:
        conn.request(
            method,
            path,
            body=body,
            headers={"Accept-Encoding": ACCEPT_ENCODING, **(headers or {})},
        )
        peer = conn.sock.getsockname()[0]
        raw = conn.getresponse()
        wire = raw.read()
        response = Response(
            raw.status, {k.lower(): v for k, v in raw.getheaders()}, wire, peer=peer
        )
    finally:
        conn.close()
    response.body = decode(response.wire, response.encoding)
    return response


def wait_ready(caddy: subprocess.Popen[bytes], scheme: str) -> None:
    """Wait for caddy to listen on the `scheme` address; for https, to have its certificate."""
    deadline = time.monotonic() + READY_TIMEOUT_S
    while time.monotonic() < deadline:
        if caddy.poll() is not None:
            raise RuntimeError(f"caddy exited with {caddy.returncode}")
        try:
            if scheme == "https":
                if tls_handshake(ANY_GROUP).group:
                    return
            else:
                with socket.create_connection(("127.0.0.1", CADDY_PORT), timeout=1):
                    return
        except OSError:
            pass
        time.sleep(0.2)
    raise RuntimeError(
        f"caddy did not serve {scheme} within {READY_TIMEOUT_S}s"
    )


# --- TLS handshakes -----------------------------------------------------------
# Python's ssl module cannot offer a single key exchange group such as
# X25519MLKEM768, so the handshakes go through the OpenSSL Python itself links.

_SSL_CTRL_SET_TLSEXT_HOSTNAME = 55
_SSL_CTRL_SET_GROUPS_LIST = 92
ANY_GROUP = "X25519MLKEM768:X25519:secp384r1:prime256v1"


def _openssl() -> tuple[ctypes.CDLL, ctypes.CDLL]:
    libssl, libcrypto = ctypes.CDLL("libssl.so.3"), ctypes.CDLL("libcrypto.so.3")
    ptr, i, long = ctypes.c_void_p, ctypes.c_int, ctypes.c_long
    for lib, name, restype, argtypes in [
        (libssl, "TLS_client_method", ptr, []),
        (libssl, "SSL_CTX_new", ptr, [ptr]),
        (libssl, "SSL_CTX_ctrl", long, [ptr, i, long, ctypes.c_char_p]),
        (libssl, "SSL_CTX_free", None, [ptr]),
        (libssl, "SSL_new", ptr, [ptr]),
        (libssl, "SSL_ctrl", long, [ptr, i, long, ctypes.c_char_p]),
        (libssl, "SSL_set_fd", i, [ptr, i]),
        (libssl, "SSL_connect", i, [ptr]),
        (libssl, "SSL_get0_group_name", ctypes.c_char_p, [ptr]),
        (libssl, "SSL_get1_peer_certificate", ptr, [ptr]),
        (libssl, "SSL_free", None, [ptr]),
        (libcrypto, "X509_get0_pubkey", ptr, [ptr]),
        (libcrypto, "X509_free", None, [ptr]),
        (
            libcrypto,
            "EVP_PKEY_get_group_name",
            i,
            [ptr, ctypes.c_char_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)],
        ),
        (libcrypto, "ERR_get_error", ctypes.c_ulong, []),
        (libcrypto, "ERR_error_string_n", None, [ctypes.c_ulong, ctypes.c_char_p, ctypes.c_size_t]),
    ]:
        function = getattr(lib, name)
        function.restype, function.argtypes = restype, argtypes
    return libssl, libcrypto


@dataclass
class Handshake:
    group: str  # the negotiated key exchange group, "" if the handshake failed
    key_group: str  # the curve of the served certificate's key
    error: str  # OpenSSL's errors when the handshake failed


def tls_handshake(groups: str) -> Handshake:
    """Handshake with Caddy's HTTPS address (SNI localhost) offering only `groups`."""
    libssl, libcrypto = _openssl()
    ctx = libssl.SSL_CTX_new(libssl.TLS_client_method())
    conn = None
    try:
        if libssl.SSL_CTX_ctrl(ctx, _SSL_CTRL_SET_GROUPS_LIST, 0, groups.encode()) != 1:
            raise ValueError(f"{ssl.OPENSSL_VERSION} does not know the groups {groups!r}")
        with socket.create_connection(("127.0.0.1", CADDY_TLS_PORT), timeout=10) as sock:
            # OpenSSL needs a blocking socket; the receive timeout still bounds it.
            sock.setblocking(True)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVTIMEO, struct.pack("ll", 10, 0))
            conn = libssl.SSL_new(ctx)
            libssl.SSL_ctrl(conn, _SSL_CTRL_SET_TLSEXT_HOSTNAME, 0, b"localhost")
            libssl.SSL_set_fd(conn, sock.fileno())
            if libssl.SSL_connect(conn) != 1:
                errors = []
                while code := libcrypto.ERR_get_error():
                    text = ctypes.create_string_buffer(256)
                    libcrypto.ERR_error_string_n(code, text, len(text))
                    errors.append(text.value.decode())
                return Handshake("", "", "; ".join(errors) or "handshake failed")
            cert = libssl.SSL_get1_peer_certificate(conn)
            key_group = ctypes.create_string_buffer(80)
            libcrypto.EVP_PKEY_get_group_name(
                libcrypto.X509_get0_pubkey(cert), key_group, len(key_group), None
            )
            libcrypto.X509_free(cert)
            return Handshake(libssl.SSL_get0_group_name(conn).decode(), key_group.value.decode(), "")
    finally:
        if conn:
            libssl.SSL_free(conn)
        libssl.SSL_CTX_free(ctx)


# --- checks -----------------------------------------------------------------


def describe(path: str, response: Response) -> str:
    encoding = response.encoding or "identity"
    return (
        f"{path}: {response.status} content-type={response.headers.get('content-type', '')} "
        f"content-encoding={encoding} wire={len(response.wire)}B decoded={len(response.body)}B"
    )


def check_proxied(stub: str, path: str) -> Callable[[], str]:
    """`path` reaches `stub` with the path unchanged, and the decoded body is the stub's."""

    def check() -> str:
        response = request("GET", path)
        assert response.status == 200, f"status {response.status}"
        assert response.headers.get("x-stub") == stub, (
            f"answered by {response.headers.get('x-stub')!r}, not {stub!r}"
        )
        assert response.headers.get("x-stub-path") == path, (
            f"upstream saw {response.headers.get('x-stub-path')!r}"
        )
        content_type, body = expected_response(stub, path)
        assert response.headers.get("content-type") == content_type, (
            response.headers.get("content-type")
        )
        assert response.body == body, "decoded body differs from what the upstream sent"
        return describe(path, response)

    return check


def check_rest_api() -> str:
    path = "/hafah-api/version"
    summary = check_proxied("varnish", path)()
    response = request("GET", path)
    assert response.headers.get("access-control-allow-origin") == "*", (
        "no CORS header on a REST API response"
    )
    return summary


JSONRPC_PAYLOAD = b'{"jsonrpc":"2.0","method":"condenser_api.get_dynamic_global_properties","params":[],"id":1}'


def request_jsonrpc(accept: str = ACCEPT_ENCODING) -> Response:
    return request(
        "POST",
        "/",
        body=JSONRPC_PAYLOAD,
        headers={"Content-Type": "application/json", "Accept-Encoding": accept},
    )


def check_jsonrpc_post() -> str:
    response = request_jsonrpc()
    assert response.status == 200, f"status {response.status}"
    assert response.headers.get("x-stub") == "drone", (
        f"answered by {response.headers.get('x-stub')!r}"
    )
    assert response.headers.get("access-control-allow-origin") == "*", (
        "no CORS header on a JSON-RPC response"
    )
    assert response.body == expected_response("drone", "/")[1]
    return describe("POST /", response)


def check_robots() -> str:
    response = request("GET", "/robots.txt")
    assert response.status == 200, f"status {response.status}"
    assert b"Disallow: /blog/" in response.body, response.body[:200]
    return describe("/robots.txt", response)


def check_cors_preflight() -> str:
    response = request("OPTIONS", "/hafah-api/version")
    assert response.status == 204, f"status {response.status}"
    assert response.headers.get("access-control-allow-origin") == "*"
    return describe("OPTIONS /hafah-api/version", response)


def check_precompressed_passthrough(stub: str, path: str) -> Callable[[], str]:
    """An upstream's own gzip reaches the client encoded once, not twice."""

    def check() -> str:
        response = request("GET", path)
        assert response.status == 200, f"status {response.status}"
        assert response.headers.get("x-stub") == stub
        assert response.encoding == "gzip", (
            f"content-encoding {response.encoding!r}, expected the upstream's gzip"
        )
        assert response.body == expected_response(stub, path)[1], (
            "body is not the upstream's"
        )
        return describe(path, response)

    return check


def fetch(path: str, accept: str) -> Response:
    """GET `path`, or the JSON-RPC call for `POST /`."""
    if path == "POST /":
        return request_jsonrpc(accept)
    return request("GET", path, headers={"Accept-Encoding": accept})


def check_compressed(
    stub: str, path: str, accept: str, encoding: str
) -> Callable[[], str]:
    """With `Accept-Encoding: accept`, `path` comes back `encoding`-encoded, at most a third of its size."""

    def check() -> str:
        response = fetch(path, accept)
        assert response.status == 200, f"status {response.status}"
        assert response.headers.get("x-stub") == stub, (
            f"answered by {response.headers.get('x-stub')!r}, not {stub!r}"
        )
        assert response.encoding == encoding, (
            f"content-encoding {response.encoding!r}, expected {encoding!r}"
        )
        assert response.body == expected_response(stub, upstream_path(path))[1], (
            "decoded body differs from what the upstream sent"
        )
        assert len(response.wire) * 3 <= len(response.body), (
            f"{len(response.wire)}B on the wire for {len(response.body)}B"
        )
        return describe(path, response)

    return check


def check_not_compressed(stub: str, path: str) -> Callable[[], str]:
    """`path` comes back without a Content-Encoding, as the upstream sent it."""

    def check() -> str:
        response = fetch(path, ACCEPT_ENCODING)
        assert response.status == 200, f"status {response.status}"
        assert response.headers.get("x-stub") == stub, (
            f"answered by {response.headers.get('x-stub')!r}, not {stub!r}"
        )
        assert response.encoding == "", f"content-encoding {response.encoding!r}"
        assert response.wire == expected_response(stub, upstream_path(path))[1], (
            "body differs from what the upstream sent"
        )
        return describe(path, response)

    return check


def upstream_path(path: str) -> str:
    return "/" if path == "POST /" else path


FORGED = "203.0.113.9"
# The peer the forged address claims to have relayed for: private_ranges trusts it.
TRUSTED_HOP = "10.0.0.5"
HAF_FYP_API = "/haf-fyp-api/v1/feed"


def check_client_address(
    route: str, sent: str | None, client: str | None
) -> Callable[[], str]:
    """`route` ("POST /" or a GET path) sent with `X-Forwarded-For: sent` (none if
    None) reaches the upstream with X-Forwarded-For and X-Real-IP each one line of
    exactly `client`, or of the peer's own address if `client` is None."""

    def check() -> str:
        headers = {} if sent is None else {"X-Forwarded-For": sent}
        if route == "POST /":
            response = request(
                "POST",
                "/",
                body=JSONRPC_PAYLOAD,
                headers={"Content-Type": "application/json", **headers},
            )
        else:
            response = request("GET", route, headers=headers)
        assert response.status == 200, f"status {response.status}"
        expected = client or response.peer
        received = {
            name: response.headers.get(f"x-stub-{name.lower()}")
            for name in ("X-Forwarded-For", "X-Real-IP")
        }
        assert received == {"X-Forwarded-For": expected, "X-Real-IP": expected}, (
            f"sent X-Forwarded-For {sent!r} from {response.peer}; upstream "
            f"{response.headers.get('x-stub')!r} received {received}, expected {expected!r}"
        )
        return f"{route} sent {sent!r} from {response.peer}: upstream received {received}"

    return check


def client_address_checks(peer_trusted: bool) -> list[tuple[str, Callable[[], str]]]:
    """Upstreams get the client Caddy determined: a trusted peer's forwarded client,
    otherwise the peer itself, whatever X-Forwarded-For the caller sent."""
    checks = []
    for label, route in (("rest api", REST_API), ("json-rpc", "POST /"), ("haf_fyp api", HAF_FYP_API)):
        checks += [
            (f"{label}: no X-Forwarded-For gives the peer", check_client_address(route, None, None)),
            (
                f"{label}: X-Forwarded-For from {'a trusted' if peer_trusted else 'an untrusted'} peer "
                f"{'honoured' if peer_trusted else 'discarded'}",
                check_client_address(route, FORGED, FORGED if peer_trusted else None),
            ),
        ]
    if peer_trusted:
        checks += [
            (
                "rest api: client forwarded through two trusted hops",
                check_client_address(REST_API, f"{FORGED}, {TRUSTED_HOP}", FORGED),
            ),
            (
                "json-rpc: forged entry left of the client dropped",
                check_client_address("POST /", f"198.51.100.7, {FORGED}", FORGED),
            ),
            ("blog: forwarded client honoured", check_client_address("/blog", FORGED, FORGED)),
            ("swagger: forwarded client honoured", check_client_address("/", FORGED, FORGED)),
        ]
    else:
        checks += [
            ("blog: forged X-Forwarded-For discarded", check_client_address("/blog", FORGED, None)),
            ("swagger: forged X-Forwarded-For discarded", check_client_address("/", FORGED, None)),
        ]
    return checks


RATE_LIMIT_EVENTS = 5
RATE_LIMIT_ENV = {
    "CADDY_RATE_LIMIT_EVENTS": str(RATE_LIMIT_EVENTS),
    "CADDY_RATE_LIMIT_WINDOW": "10m",
}
# Loopback addresses standing in for the stack's network. The default
# CADDY_TRUSTED_PROXIES trusts every loopback peer, as it does a LAN client.
STACK_SUBNETS = "127.0.1.0/24 ::1/128"


def check_rate_limit(
    source: str, limited: bool, forwarded_for: str | None = None
) -> Callable[[], str]:
    """Requests from `source` (with `X-Forwarded-For: forwarded_for` if given) beyond the
    limit get 429 if `limited`, else 200. Each check needs a client address of its own:
    the counts last for the whole variant."""

    def check() -> str:
        headers = {} if forwarded_for is None else {"X-Forwarded-For": forwarded_for}
        responses = [
            request("GET", SMALL_PATH, headers=headers, source=source)
            for _ in range(RATE_LIMIT_EVENTS * 2)
        ]
        peers = {response.peer for response in responses}
        assert peers == {source}, f"sent from {peers}, not {source}"
        statuses = [response.status for response in responses]
        beyond = 429 if limited else 200
        assert statuses == [200] * RATE_LIMIT_EVENTS + [beyond] * RATE_LIMIT_EVENTS, statuses
        return f"from {source}, X-Forwarded-For {forwarded_for!r}: {statuses}"

    return check


RATE_LIMIT_CHECKS: list[tuple[str, Callable[[], str]]] = [
    ("stack peer not limited", check_rate_limit("127.0.1.1", limited=False)),
    ("IPv6 stack peer not limited", check_rate_limit("::1", limited=False)),
    ("other peer limited", check_rate_limit("127.0.2.1", limited=True)),
    (
        "other peer forging a stack X-Forwarded-For limited",
        check_rate_limit("127.0.2.2", limited=True, forwarded_for="127.0.1.2"),
    ),
    (
        "stack peer forwarding an outside client limited",
        check_rate_limit("127.0.1.3", limited=True, forwarded_for=FORGED),
    ),
]

# Caddy takes a forwarded address as client_ip only if it isn't itself a trusted proxy's,
# as every stack address is under the default CADDY_TRUSTED_PROXIES.
FORGED_CLIENT_CHECKS: list[tuple[str, Callable[[], str]]] = [
    (
        "relay forwarding a stack address limited",
        check_rate_limit("127.0.2.1", limited=True, forwarded_for="127.0.1.2"),
    ),
]

NO_STACK_SUBNETS_CHECKS: list[tuple[str, Callable[[], str]]] = [
    ("stack peer limited", check_rate_limit("127.0.1.1", limited=True)),
    ("other peer limited", check_rate_limit("127.0.2.1", limited=True)),
]


def check_key(curve: str) -> Callable[[], str]:
    """The certificate Caddy serves over HTTPS has a key on `curve` (OpenSSL's name)."""

    def check() -> str:
        handshake = tls_handshake(ANY_GROUP)
        assert handshake.group, f"handshake failed: {handshake.error}"
        assert handshake.key_group == curve, f"certificate key on {handshake.key_group!r}"
        return f"certificate key on {handshake.key_group}"

    return check


def check_group_accepted(group: str) -> Callable[[], str]:
    """A client offering only the key exchange group `group` completes the handshake."""

    # OpenSSL names the negotiated P-256 group by its TLS name.
    negotiated = {"prime256v1": "secp256r1"}.get(group, group)

    def check() -> str:
        handshake = tls_handshake(group)
        assert handshake.group.lower() == negotiated.lower(), (
            f"negotiated {handshake.group!r}: {handshake.error}"
        )
        return f"{group} only: negotiated {handshake.group}"

    return check


def check_group_refused(group: str) -> Callable[[], str]:
    """A client offering only the key exchange group `group` gets a handshake failure alert."""

    def check() -> str:
        handshake = tls_handshake(group)
        assert not handshake.group, f"negotiated {handshake.group!r}"
        assert "handshake failure" in handshake.error, handshake.error
        return f"{group} only: {handshake.error}"

    return check


def check_tls_config(key_type: str, curves: list[str], ca: str) -> Callable[[], str]:
    """Caddy's running config: every certificate policy has `key_type`, the HTTPS
    server offers `curves` and has its issuer from `ca`, and the HTTP server has no TLS."""

    def check() -> str:
        conn = http.client.HTTPConnection(CADDY_ADMIN, timeout=10)
        try:
            conn.request("GET", "/config/apps")
            apps = json.loads(conn.getresponse().read())
        finally:
            conn.close()
        policies = apps["tls"]["automation"]["policies"]
        assert all(policy.get("key_type") == key_type for policy in policies), policies
        issuers = [i for policy in policies for i in policy.get("issuers", [])]
        assert any(i.get("ca") == ca for i in issuers), issuers
        servers = {
            tuple(server["listen"]): server.get("tls_connection_policies")
            for server in apps["http"]["servers"].values()
        }
        https_policies = servers[(f":{CADDY_TLS_PORT}",)]
        assert https_policies[0]["curves"] == curves, https_policies
        assert servers[(f":{CADDY_PORT}",)] is None, servers
        return f"key_type {key_type}, curves {curves}, issuers {issuers}"

    return check


BLOG_JS = "/blog/_next/static/chunks/9007-053f889d0a75a024.js"


CHECKS: list[tuple[str, Callable[[], str]]] = [
    ("blog root", check_proxied("denser-blog", "/blog")),
    ("blog page", check_proxied("denser-blog", "/blog/trending")),
    ("blog js asset", check_proxied("denser-blog", BLOG_JS)),
    ("wallet root", check_proxied("denser-wallet", "/wallet")),
    (
        "wallet js asset",
        check_proxied("denser-wallet", "/wallet/_next/static/chunks/main-app.js"),
    ),
    ("explorer root", check_proxied("block-explorer-ui", "/explorer")),
    (
        "explorer js asset",
        check_proxied("block-explorer-ui", "/explorer/_next/static/chunks/app.js"),
    ),
    ("rest api via varnish", check_rest_api),
    ("lite json-rpc spec via varnish", check_proxied("varnish", "/lite-api/")),
    ("json-rpc post to root", check_jsonrpc_post),
    ("fallback to swagger", check_proxied("swagger", "/")),
    ("robots.txt", check_robots),
    ("cors preflight", check_cors_preflight),
    (
        "upstream-encoded ui response passes through",
        check_precompressed_passthrough("denser-blog", PRECOMPRESSED_PATHS[0]),
    ),
    (
        "upstream-encoded api response passes through",
        check_precompressed_passthrough("varnish", PRECOMPRESSED_PATHS[1]),
    ),
    (
        "blog js compressed",
        check_compressed("denser-blog", BLOG_JS, ACCEPT_ENCODING, "zstd"),
    ),
    (
        "blog js gzip for gzip-only client",
        check_compressed(
            "denser-blog",
            "/blog/_next/static/chunks/3737-2496fbddf4b51e75.js",
            "gzip",
            "gzip",
        ),
    ),
    (
        "blog page compressed",
        check_compressed("denser-blog", "/blog/trending", ACCEPT_ENCODING, "zstd"),
    ),
    (
        "wallet js compressed",
        check_compressed(
            "denser-wallet",
            "/wallet/_next/static/chunks/main-app.js",
            ACCEPT_ENCODING,
            "zstd",
        ),
    ),
    (
        "explorer js compressed",
        check_compressed(
            "block-explorer-ui",
            "/explorer/_next/static/chunks/app.js",
            ACCEPT_ENCODING,
            "zstd",
        ),
    ),
    (
        "rest api compressed",
        check_compressed("varnish", REST_API, ACCEPT_ENCODING, "zstd"),
    ),
    (
        "rest api gzip for gzip-only client",
        check_compressed("varnish", REST_API, "gzip", "gzip"),
    ),
    (
        "json-rpc compressed",
        check_compressed("drone", "POST /", ACCEPT_ENCODING, "zstd"),
    ),
    (
        "json-rpc gzip for gzip-only client",
        check_compressed("drone", "POST /", "gzip", "gzip"),
    ),
    (
        "swagger compressed",
        check_compressed("swagger", "/", ACCEPT_ENCODING, "zstd"),
    ),
    (
        "rest api under 1 KB not compressed",
        check_not_compressed("varnish", SMALL_PATH),
    ),
    *client_address_checks(peer_trusted=True),
]

OFF_CHECKS: list[tuple[str, Callable[[], str]]] = [
    ("blog js not compressed", check_not_compressed("denser-blog", BLOG_JS)),
    ("blog page not compressed", check_not_compressed("denser-blog", "/blog/trending")),
    ("rest api not compressed", check_not_compressed("varnish", REST_API)),
    ("json-rpc not compressed", check_not_compressed("drone", "POST /")),
    ("swagger not compressed", check_not_compressed("swagger", "/")),
    (
        "upstream-encoded response passes through",
        check_precompressed_passthrough("denser-blog", PRECOMPRESSED_PATHS[0]),
    ),
]

# The site-wide `encode` caddy/snippets/README.md told operators to add as
# caddy/snippets/compression.snippet before compression was on by default. With it,
# every route passes through two `encode` handlers; each response must still be
# encoded exactly once.
COMPRESSION_SNIPPET = """encode {
  zstd
  gzip
  minimum_length 1024
}
"""

SNIPPET_CHECKS: list[tuple[str, Callable[[], str]]] = [
    (
        "blog js compressed once",
        check_compressed("denser-blog", BLOG_JS, ACCEPT_ENCODING, "zstd"),
    ),
    (
        "blog js gzip once for gzip-only client",
        check_compressed(
            "denser-blog",
            "/blog/_next/static/chunks/3737-2496fbddf4b51e75.js",
            "gzip",
            "gzip",
        ),
    ),
    (
        "blog page compressed once",
        check_compressed("denser-blog", "/blog/trending", ACCEPT_ENCODING, "zstd"),
    ),
    (
        "wallet js compressed once",
        check_compressed(
            "denser-wallet",
            "/wallet/_next/static/chunks/main-app.js",
            ACCEPT_ENCODING,
            "zstd",
        ),
    ),
    (
        "explorer js compressed once",
        check_compressed(
            "block-explorer-ui",
            "/explorer/_next/static/chunks/app.js",
            ACCEPT_ENCODING,
            "zstd",
        ),
    ),
    (
        "upstream-encoded ui response passes through",
        check_precompressed_passthrough("denser-blog", PRECOMPRESSED_PATHS[0]),
    ),
    (
        "upstream-encoded api response passes through",
        check_precompressed_passthrough("varnish", PRECOMPRESSED_PATHS[1]),
    ),
    (
        "rest api compressed once",
        check_compressed("varnish", REST_API, ACCEPT_ENCODING, "zstd"),
    ),
    (
        "rest api gzip once for gzip-only client",
        check_compressed("varnish", REST_API, "gzip", "gzip"),
    ),
    (
        "json-rpc compressed once",
        check_compressed("drone", "POST /", ACCEPT_ENCODING, "zstd"),
    ),
    (
        "rest api under 1 KB not compressed",
        check_not_compressed("varnish", SMALL_PATH),
    ),
]

DEFAULT_CURVES = ["x25519mlkem768", "x25519", "secp384r1"]

TLS_CHECKS: list[tuple[str, Callable[[], str]]] = [
    ("certificate key is P-384", check_key("secp384r1")),
    ("prime256v1-only client refused", check_group_refused("prime256v1")),
    ("X25519MLKEM768-only client accepted", check_group_accepted("X25519MLKEM768")),
    ("X25519-only client accepted", check_group_accepted("X25519")),
    ("secp384r1-only client accepted", check_group_accepted("secp384r1")),
]

P256_CHECKS: list[tuple[str, Callable[[], str]]] = [
    ("certificate key is P-256", check_key("prime256v1")),
    ("prime256v1-only client accepted", check_group_accepted("prime256v1")),
]

HTTPS_SITE = f"https://localhost:{CADDY_TLS_PORT}"
MIXED_SITES = {
    "CADDY_SITES": f"http://localhost:{CADDY_PORT}, {HTTPS_SITE}",
    "CADDY_TLS_SELF_SIGNED": "true",
}
ACME_CA = "https://acme.invalid/directory"
# An operator's own `tls` directive (caddy/snippets/README.md); its CA is never reached.
TLS_SNIPPET = f"""tls admin@example.test {{
  ca {ACME_CA}
}}
"""

# (name prefix, environment overrides, snippet files to add to caddy/snippets,
#  the address the checks request: "http" or "https", checks)
VARIANTS: list[
    tuple[
        str, dict[str, str], dict[str, str], str, list[tuple[str, Callable[[], str]]]
    ]
] = [
    ("", {}, {}, "http", CHECKS),
    ("compression off: ", {"CADDY_COMPRESSION": "off"}, {}, "http", OFF_CHECKS),
    (
        "compression.snippet: ",
        {},
        {"compression.snippet": COMPRESSION_SNIPPET},
        "http",
        SNIPPET_CHECKS,
    ),
    (
        "https only: ",
        {
            "CADDY_SITES": "",
            "PUBLIC_HOSTNAME": f"localhost:{CADDY_TLS_PORT}",
            "CADDY_TLS_SELF_SIGNED": "true",
        },
        {},
        "https",
        TLS_CHECKS,
    ),
    (
        "untrusted peer: ",
        {"CADDY_TRUSTED_PROXIES": "192.0.2.0/24"},
        {},
        "http",
        client_address_checks(peer_trusted=False),
    ),
    (
        "no trusted proxies: ",
        {"CADDY_TRUSTED_PROXIES": ""},
        {},
        "http",
        client_address_checks(peer_trusted=False),
    ),
    (
        "rate limit: ",
        {**RATE_LIMIT_ENV, "DOCKER_NETWORK_SUBNETS": STACK_SUBNETS},
        {},
        "http",
        RATE_LIMIT_CHECKS,
    ),
    (
        "rate limit, only a relay trusted: ",
        {
            **RATE_LIMIT_ENV,
            "DOCKER_NETWORK_SUBNETS": STACK_SUBNETS,
            "CADDY_TRUSTED_PROXIES": "127.0.2.0/24",
        },
        {},
        "http",
        FORGED_CLIENT_CHECKS,
    ),
    ("rate limit, no stack subnets: ", RATE_LIMIT_ENV, {}, "http", NO_STACK_SUBNETS_CHECKS),
    ("mixed http: ", MIXED_SITES, {}, "http", CHECKS),
    ("mixed https: ", MIXED_SITES, {}, "https", TLS_CHECKS + CHECKS),
    (
        "http any host: ",
        {"CADDY_SITES": f"http://:{CADDY_PORT}", "CADDY_TLS_SELF_SIGNED": "true"},
        {},
        "http",
        CHECKS,
    ),
    (
        "p256 and caddy's curves: ",
        {
            "CADDY_SITES": HTTPS_SITE,
            "CADDY_TLS_SELF_SIGNED": "true",
            "CADDY_TLS_KEY_TYPE": "p256",
            "CADDY_TLS_CURVES": "",
        },
        {},
        "https",
        P256_CHECKS,
    ),
    (
        "tls.snippet: ",
        {"CADDY_SITES": f"http://localhost:{CADDY_PORT}, https://api.example.test:{CADDY_TLS_PORT}"},
        {"tls.snippet": TLS_SNIPPET},
        "http",
        [
            ("config keeps key type and curves", check_tls_config("p384", DEFAULT_CURVES, ACME_CA)),
            ("rest api via varnish", check_rest_api),
            ("fallback to swagger", check_proxied("swagger", "/")),
        ],
    ),
]


# --- caddy/entrypoint.sh ------------------------------------------------------

# `ip route` and `ip -6 route` as the caddy image's busybox prints them in a container
# on one Docker network with IPv6 enabled.
ROUTES_IPV4 = """default via 172.18.0.1 dev eth0 
172.18.0.0/16 dev eth0 scope link  src 172.18.0.2 
"""
ROUTES_IPV6 = """fd27:19c0:8d7a:3::/64 dev eth0  metric 256 
fe80::/64 dev eth0  metric 256 
default via fd27:19c0:8d7a:3::1 dev eth0  metric 1024 
"""
SECOND_NETWORK_ROUTE = "172.19.0.0/16 dev eth1 scope link  src 172.19.0.2 \n"


def check_detected_subnets(ipv4: str, ipv6: str, expected: str) -> Callable[[], str]:
    """With these routes, entrypoint.sh hands Caddy DOCKER_NETWORK_SUBNETS=`expected`."""

    def check() -> str:
        with tempfile.TemporaryDirectory() as bin_dir:
            stub = os.path.join(bin_dir, "ip")
            with open(stub, "w", encoding="utf-8") as handle:
                handle.write(
                    "#!/bin/sh\n"
                    f'if [ "$1" = -6 ]; then printf %s {shlex.quote(ipv6)}; '
                    f"else printf %s {shlex.quote(ipv4)}; fi\n"
                )
            os.chmod(stub, 0o755)
            result = subprocess.run(
                [
                    "sh",
                    os.path.join(REPO, "caddy", "entrypoint.sh"),
                    *("sh", "-c", 'echo "subnets=$DOCKER_NETWORK_SUBNETS"'),
                ],
                env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"},
                capture_output=True,
                text=True,
                check=True,
            )
        assert result.stdout.splitlines()[-1] == f"subnets={expected}", result.stdout
        return result.stdout

    return check


ENTRYPOINT_CHECKS: list[tuple[str, Callable[[], str]]] = [
    (
        "IPv4 and IPv6 subnets detected",
        check_detected_subnets(
            ROUTES_IPV4, ROUTES_IPV6, "172.18.0.0/16 fd27:19c0:8d7a:3::/64"
        ),
    ),
    (
        "IPv4-only network detected",
        check_detected_subnets(ROUTES_IPV4, "", "172.18.0.0/16"),
    ),
    (
        "several networks give no subnets",
        check_detected_subnets(ROUTES_IPV4 + SECOND_NETWORK_ROUTE, ROUTES_IPV6, ""),
    ),
]


# --- runner -----------------------------------------------------------------


def write_junit(path: str, results: list[tuple[str, float, str, str | None]]) -> None:
    failures = sum(1 for result in results if result[3] is not None)
    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<testsuite name="caddy-smoke" tests="{len(results)}" failures="{failures}" errors="0" skipped="0" '
        f'time="{sum(r[1] for r in results):.3f}">',
    ]
    for name, seconds, out, failure in results:
        case = f'<testcase classname="caddy-smoke" name={quoteattr(name)} time="{seconds:.3f}">'
        if failure is not None:
            case += f"<failure message={quoteattr(failure.splitlines()[-1] if failure else 'failed')}>{escape(failure)}</failure>"
        if out:
            case += f"<system-out>{escape(out)}</system-out>"
        lines.append(case + "</testcase>")
    lines.append("</testsuite>")
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")


def run_checks(
    checks: list[tuple[str, Callable[[], str]]], prefix: str
) -> list[tuple[str, float, str, str | None]]:
    results = []
    for short_name, check in checks:
        name = prefix + short_name
        started = time.monotonic()
        try:
            out, failure = check(), None
            print(f"PASS {name}: {out}")
        except Exception as error:  # noqa: BLE001 - every failure is a case's result
            out, failure = (
                "",
                f"{type(error).__name__}: {error}\n{traceback.format_exc()}",
            )
            print(f"FAIL {name}: {type(error).__name__}: {error}")
        results.append((name, time.monotonic() - started, out, failure))
    return results


def run_variant(
    out_dir: str,
    prefix: str,
    env_overrides: dict[str, str],
    snippets: dict[str, str],
    scheme: str,
    checks: list[tuple[str, Callable[[], str]]],
) -> list[tuple[str, float, str, str | None]]:
    """Render the template under `env_overrides` with `snippets` added, start caddy on it,
    and run `checks` against its `scheme` address."""
    label = re.sub(r"[^a-z0-9]+", "-", prefix.lower()).strip("-") or "default"
    conf = os.path.join(out_dir, f"caddy-smoke-etc-{label}")
    # Fresh per variant: a certificate left by another variant would keep its key type.
    xdg = os.path.join(out_dir, f"caddy-smoke-xdg-{label}")
    shutil.rmtree(xdg, ignore_errors=True)
    env = {**caddy_env(xdg), **env_overrides}
    caddy = None
    try:
        subprocess.run(
            [os.path.join(REPO, ".aidev", "caddy-render.sh"), conf], env=env, check=True
        )
        for name, text in snippets.items():
            with open(
                os.path.join(conf, "snippets", name), "w", encoding="utf-8"
            ) as handle:
                handle.write(text)
        caddyfile = os.path.join(conf, "Caddyfile")
        point_upstreams_at_stubs(caddyfile)
        with open(os.path.join(out_dir, f"caddy-{label}.log"), "wb") as log:
            caddy = subprocess.Popen(
                ["caddy", "run", "--config", caddyfile, "--adapter", "caddyfile"],
                cwd=conf,
                env=env,
                stdout=log,
                stderr=subprocess.STDOUT,
            )
        wait_ready(caddy, scheme)
        TARGET.scheme = scheme
        TARGET.context = None
        if scheme == "https":
            TARGET.context = ssl.create_default_context(
                cafile=os.path.join(
                    xdg, "data", "caddy", "pki", "authorities", "local", "root.crt"
                )
            )
        return run_checks(checks, prefix)
    except Exception:  # noqa: BLE001 - a setup failure is reported as one failing case
        failure = traceback.format_exc()
        print(failure, file=sys.stderr)
        return [(f"{prefix}caddy starts with the rendered Caddyfile", 0.0, "", failure)]
    finally:
        if caddy is not None and caddy.poll() is None:
            caddy.send_signal(signal.SIGTERM)
            try:
                caddy.wait(timeout=10)
            except subprocess.TimeoutExpired:
                caddy.kill()


def main(out_dir: str) -> int:
    out_dir = os.path.abspath(out_dir)
    os.makedirs(out_dir, exist_ok=True)
    start_stubs()
    results = run_checks(ENTRYPOINT_CHECKS, "entrypoint: ")
    for prefix, env_overrides, snippets, scheme, checks in VARIANTS:
        results += run_variant(out_dir, prefix, env_overrides, snippets, scheme, checks)
    write_junit(os.path.join(out_dir, "caddy-smoke.xml"), results)
    return 1 if any(result[3] is not None for result in results) else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} OUT_DIR")
    sys.exit(main(sys.argv[1]))
