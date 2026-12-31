# haf_api_node under AIDEV

AIDEV verifies changes to this repository through the slots in `project.yaml`,
integrates them into `aidev/integration`, and hands that off to `develop` by merge request
(`aidev handoff haf-api-node --session <name>`, `branches.handoff`): it merges `develop` into
the session first, so neither branch is rewritten, then opens the merge request and arms auto-merge. GitLab CI doesn't run for AIDEV branches
(`ai/*`, `session/*`, pushes to `aidev/integration`); see `.gitlab-ci.yml` `workflow:`.

## Suites

`.aidev/run-checks.sh <suite> <step>...` runs the named steps and writes
`test-results/<suite>/junit.xml`, one test case per step, with the step's log tail as
the failure body. `caddy-validate` and `caddy-smoke` also write one case per variant
or route (`caddy-validate.xml`, `caddy-smoke.xml`).

| Step | What |
|---|---|
| `compose-lint` | `dclint` on `*.yaml ci/compose.yml */compose*.yml` with CI's disabled rules (CI's `lint-docker-compose`) |
| `shellcheck` | `shellcheck -f gcc healthchecks/checks/*.sh healthchecks/*.sh` (CI's `lint-shellcheck`), plus the dataset-transfer scripts, `repair_permissions.sh`, `zfs_dataset_layout.sh`, `shared_memory_freshness.sh` and `.aidev/`'s own scripts |
| `log-rotation` | `python3 log_rotation/sync_log_rotation.py --check` (CI's `check-log-rotation`) |
| `massive-sync-pacing` | `ci/scripts/test-massive-sync-pacing.sh`: checks that `haf_base.yaml` runs `haf/massive_sync_pacing.sh`, then runs the script against a stand-in HAF in `postgres:18`; that part needs a docker daemon and skips without one (as in the runtime image, which has none) |
| `shed-staleness` | `ci/scripts/test-shed-level-staleness.sh`: runs `healthchecks/healthcheck_healthcheck.sh` (with `netstat` stubbed) and `shed_level()` against a level file aged with `touch -d`: the staleness limit follows `SHED_POLL_INTERVAL` unless `SHED_LEVEL_MAX_AGE` is set, a missing file fails, and `haproxy.yaml` passes `SHED_LEVEL_MAX_AGE` |
| `caddy-validate` | `caddy/Caddyfile.tmpl` rendered with gomplate as `caddy/entrypoint.sh` does (`.aidev/caddy-render.sh`), under eight environments (defaults; public TLS with PROXY protocol, admin IPs and a stack subnet exempt from the rate limit; rate limit, admin restriction and compression off; the legacy `*_SNIPPET` variables; `postgres-public` with the layer4 snippet; `CADDY_SITES` mixing `http://` and `https://`; `CADDY_SITES=http://`; `CADDY_TLS_KEY_TYPE=p256` with an empty `CADDY_TLS_CURVES`), each checked with `caddy validate` |
| `caddy-smoke` | `.aidev/caddy_smoke.py`: `caddy run` on the rendered template (defaults, plain HTTP on `localhost:18080`), with the upstreams it names (`denser-blog`, `denser-wallet`, `block-explorer-ui`, `varnish`, `swagger`, the JSON-RPC server) rewritten to stub servers on 127.0.0.1. Checks that `/blog`, `/wallet`, `/explorer` (pages and `_next/static` JS), the REST APIs, JSON-RPC `POST /`, the swagger fallback, `robots.txt` and CORS pre-flight route as intended, that every route's responses of 1 KB or more are compressed (zstd, or gzip for a gzip-only client) and smaller ones are not, and that an upstream's own `Content-Encoding` passes through once. Then again with `CADDY_COMPRESSION=off`: nothing is compressed; and with the legacy site-wide `compression.snippet` (caddy/snippets/README.md) added: every response is still encoded exactly once. With a low rate limit and requests from different loopback addresses: peers in `DOCKER_NETWORK_SUBNETS` are not limited, while other peers (also with a forged `X-Forwarded-For`) and outside clients a stack peer forwards are, and without the variable everyone is; and `caddy/entrypoint.sh` detects the subnets from a container's routes (with `ip` stubbed). Then HTTPS with `tls internal` on `localhost:18443`, for `CADDY_SITES` HTTPS only (from `PUBLIC_HOSTNAME`), mixed with `http://localhost:18080`, and `http://:18080`: the certificate has a P-384 key, a client offering only `prime256v1` is refused and one offering only `X25519MLKEM768`, `X25519` or `secp384r1` completes the handshake (through the OpenSSL Python links, with `ctypes`), and the route checks give the same results over HTTP and HTTPS; with `CADDY_TLS_KEY_TYPE=p256` and `CADDY_TLS_CURVES=` the key is P-256 and `prime256v1` is accepted; and with an operator's `tls` directive in `snippets/tls.snippet`, Caddy's running config (admin API) keeps the key type and the curve list |

| Slot | Steps |
|---|---|
| quick, static, coverage | compose-lint, shellcheck, log-rotation, massive-sync-pacing, shed-staleness, caddy-validate |
| full, canary | those plus caddy-smoke |
| baseline, system | caddy-validate, caddy-smoke |

The smoke test sends a browser's `Accept-Encoding` (`zstd, br, gzip, deflate`) and
decodes every response by its `Content-Encoding` before comparing it with what the
stub sent; each case's output records the encoding and the size on the wire. To check a
header or an encoding on a route, add a check to `CHECKS` in `caddy_smoke.py`.

Not covered: the CI's HAF replay and API tests (`haf-node-replay`,
`haf_api_node_test`: block_log data and a docker daemon), `docker buildx bake` of
the service images, `docker compose config`, and ACME issuance (HTTPS is checked with Caddy's internal
CA only).

## The test runtime image (`runtime/`)

The checks run in a container with `--network none` and your uid. The image is CI's
`alpine:3.22.1` with `shellcheck`, `python3` + PyYAML and `py3-zstandard` from its
repositories, the `dclint` binary from CI's `dclint:alpine` image, and `caddy` +
`gomplate` from this project's own `caddy` image (with the rate_limit, layer4 and
transform-encoder plugins), all pinned by digest.

When `runtime/Dockerfile` changes (e.g. to pick up a new `caddy` image), rebuild and
re-pin **in the same commit**:

```bash
.aidev/runtime/build.sh --push   # registry digest if aidev-<input hash> exists, else build + push
# put the printed repo@sha256:<digest> into project.yaml environment.image
```

To build through a pull-through registry cache near the build host, set
`AIDEV_IMAGE_CACHE_BY_REGION` to `region=host:port` pairs, e.g.
`eu=cache.example.org:5001,*=cache2.example.org:5001`: a pair applies when its region is
a label of the host's FQDN, and `*` applies to any other host. Unset, the image is built
straight from `registry.gitlab.syncad.com`.

Run a suite by hand the same way AIDEV does:

```bash
docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work <environment.image> \
  .aidev/run-checks.sh full compose-lint shellcheck log-rotation caddy-validate caddy-smoke
```
