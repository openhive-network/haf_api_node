Place Caddyfile snippets here.  All files with extension ".snippet", will be 
automatically included in the webserver config.  There are two things you
will likely want to do by adding snippets:

## Configure TLS
By default, this config will use a self-signed SSL certificate.  To disable
the self-signed certificate, set `CADDY_TLS_SELF_SIGNED=false` in your `.env`
file.  By default, Caddy will then attempt to get a certificate using the
ACME HTTP-01 challenge.

If you need to use a different challenge type like DNS challenges, or use
static certificates, put the necessary statements in a `.snippet` file.

For example:
```
# use LetsEncrypt's staging server
tls my@email.address {
    ca https://acme-staging-v02.api.letsencrypt.org/directory
}
```

### Key type and key exchange

Caddy issues certificates with a P-384 key (`CADDY_TLS_KEY_TYPE=p384`), and HTTPS
accepts only the key exchange groups `x25519mlkem768 x25519 secp384r1`
(`CADDY_TLS_CURVES`), so a client offering only P-256 is refused.  Both are set
in `.env`; `CADDY_TLS_CURVES=` (empty) accepts Caddy's own default list instead.
They apply alongside a `tls` directive in a snippet here, so such a snippet
needs neither `key_type` nor `curves`.  If it does have `curves`, its list must
be the same as `CADDY_TLS_CURVES` (or set `CADDY_TLS_CURVES=` to use the
snippet's), and it only works when `CADDY_SITES` has no `http://` address.
The plain-HTTP addresses in `CADDY_SITES` are served without TLS settings, as
before.

A certificate Caddy already holds keeps its old key until it is next renewed
(about 30 days before it expires); restarting or reloading Caddy does not
re-key it.  To re-key at once, delete the certificate from the `caddy_data`
volume and restart Caddy.  HTTPS has no certificate until the new one is
issued, which normally takes seconds, and each re-issue counts against
LetsEncrypt's rate limits:
```bash
docker compose exec caddy sh -c 'rm -rf /data/caddy/certificates/*/your.hostname.com'
docker compose restart caddy
```

## Client address sent to upstreams

Every upstream Caddy proxies to receives `X-Forwarded-For` and `X-Real-IP` set to
exactly the client address Caddy determined (`{client_ip}`), so an upstream may
read the left-most `X-Forwarded-For` entry and needs no trusted-proxy list of its
own.  To have Caddy honour the client address that an external relay or CDN in
front of it forwards, add the relay's egress addresses to `CADDY_TRUSTED_PROXIES`
in `.env` (Cloudflare appends to the header the client sent, so its ranges belong
there when it is in front of Caddy); from any other peer, the header is discarded.

A `reverse_proxy` you add in a snippet here gets the same headers only if it
imports the shared rule:
```
reverse_proxy http://my-app:8080 {
  import client_address
}
```

## Rate limiting

Caddy limits each client address to `CADDY_RATE_LIMIT_EVENTS` requests per
`CADDY_RATE_LIMIT_WINDOW` (600 per minute by default).  The node's own services
are exempt: denser renders pages by calling the node's API through Caddy, and
would otherwise use up one client's limit.  When Caddy starts, it detects the
IPv4 and IPv6 subnets of the stack's Docker network and logs them:
```bash
docker compose logs caddy | grep 'Docker network subnets'
```

A request is exempt only when both the address that connected to Caddy and the
client address (`{client_ip}`) are in those subnets.  A LAN client is still
limited, even if it sends an `X-Forwarded-For` with a stack address, and so is an
outside client that a proxy on the stack's network forwards.

The subnets include the network's gateway, because a container that calls
`https://${PUBLIC_HOSTNAME}` normally reaches Caddy from the gateway's address.
So the exemption also covers everything else that arrives from the gateway or the
network:
- processes on the host that call Caddy through `127.0.0.1`
- outside clients that Docker passes on through its userland proxy, e.g. IPv6
  clients on a host where Docker's `ip6tables` is off
- outside clients of a proxy on the stack's network whose `X-Forwarded-For` Caddy
  doesn't use, because the proxy doesn't send it or isn't in
  `CADDY_TRUSTED_PROXIES`

Nothing is exempt when:
- Caddy is attached to more than one network, since it can't tell which one is the
  stack's (it logs `exempting none from the rate limit`)
- the Caddy image is older than this feature: updating the checkout alone isn't
  enough

### Your own rate limit in a snippet

The exemption applies only to the built-in limit.  If you define your own
`rate_limit` zone in a snippet, exempt the stack's network there too, or your
zone will throttle the node's own denser.  Find the subnets with the command
above, or with:
```bash
docker network inspect <NETWORK_NAME from .env> | grep '"Subnet"'
```

For example, to exempt a CI VLAN (`10.20.0.0/24`) as well, set
`CADDY_RATE_LIMIT_ENABLED=false` to turn off the built-in limit, and create
`rate-limit.snippet` with your own subnets in place of these:
```
rate_limit {
  zone my_limit {
    match {
      not client_ip 10.20.0.0/24
      not {
        remote_ip 172.18.0.0/16 fd27:19c0:8d7a:3::/64
        client_ip 172.18.0.0/16 fd27:19c0:8d7a:3::/64
      }
    }
    key {client_ip}
    events 600
    window 1m
  }
}
```

Docker chooses the subnets when it creates the network, so check them again if
the network is ever recreated (e.g. after `docker compose down`).

## Restrict access to the admin endpoints

By default, admin endpoints are restricted to localhost and the Docker host.
This is controlled by `CADDY_ADMIN_LOCAL_ONLY=true` (the default).

To allow additional IPs, set `CADDY_ADMIN_ALLOWED_IPS` (space-separated):
```
CADDY_ADMIN_ALLOWED_IPS=192.168.1.0/24 10.0.0.0/8
```

To disable IP restriction entirely (e.g., when using basicauth instead):
```
CADDY_ADMIN_LOCAL_ONLY=false
```

You can also add custom restrictions via snippets. For example, to require a password:

or to require a password:
```
# require the user to login with user: "haf_admin", password: "password"
# to access all /admin urls.  The username can be anything you like,
# and obviously, change the password to something secure before exposing
# this server to the world at large.
# Generate a new password hash with:
#   docker run --rm -it caddy:2.7.4-alpine caddy hash-password
@admin_password {
  protocol {$ADMIN_ENDPOINT_PROTOCOL}
  path /admin/*
}
basicauth @admin_password {
  haf_admin $2a$14$Wfk1vAajVfY52N7TL4nD3.Fls9PBL5NSjaZ.l4A8P1Az6XBemhTr2
}
```

## Compression

Caddy compresses every response of 1 KB or more by default: the UI apps
(`/blog`, `/wallet`, `/explorer`), the REST APIs, JSON-RPC, swagger and the
admin pages. It sends zstd to clients that accept it and gzip to the rest.
Most of the data the API serves up compresses well.  Calls like get_block()
generate a lot of data, and will typically compress 3x or better, which cuts
your bandwidth (and your users').  Responses an upstream has already encoded
(with a `Content-Encoding` header) are passed through unchanged.

Compression costs CPU on your server.  To turn it off, set this in your `.env`
file and restart Caddy:
```
CADDY_COMPRESSION=off
```

If you added a `compression.snippet` here to enable compression back when it
was opt-in, it is now redundant but harmless: responses are still encoded only
once.  You can delete it.  Note that it keeps compressing even with
`CADDY_COMPRESSION=off`, so delete it if you want compression off.

## Enable HSTS (HTTP Strict Transport Security)

If you're running with a valid TLS certificate and want to prevent
downgrade attacks, you can enable HSTS. This tells browsers to always
use HTTPS when connecting to your server.

**Warning:** Only enable this if:
- You have a valid (not self-signed) TLS certificate
- You're not running behind another SSL terminator that handles HSTS
- All subdomains also support HTTPS (if using includeSubDomains)

Once enabled, browsers will refuse HTTP connections for the specified
duration, even if you later disable HSTS. Start with a short max-age
for testing.

Create a file called `hsts.snippet` with:
```
header Strict-Transport-Security "max-age=31536000; includeSubDomains"
```

Options:
- `max-age=31536000` - Remember for 1 year (in seconds)
- `includeSubDomains` - Apply to all subdomains (remove if not all subdomains support HTTPS)
- `preload` - Add if you want to submit to browser preload lists (permanent commitment)

## Enable Access Logging

By default, Caddy does not log HTTP requests. To enable JSON access logging:

1. Create a file named `json-logging.snippet` in this directory:

```
log {
    output file /var/log/caddy/access.json
    format json
}
```

2. Restart Caddy:
```bash
docker compose restart caddy
```

3. Logs will be written to `${HAF_DATA_DIRECTORY}/logs/caddy/access.json`

### Log Format

Each line is a JSON object:
```json
{"level":"info","ts":1706886400.123,"logger":"http.log.access","msg":"handled request","request":{"remote_ip":"192.168.1.1","method":"POST","uri":"/","host":"api.example.com"},"status":200,"size":1234,"duration":0.001234}
```

### Log Rotation

If you enable the `logrotate` profile, Caddy logs are automatically rotated daily
with 30 days retention. See `logrotate/logrotate.d/caddy`.

### Disabling Logging

To disable logging, simply remove or rename the `json-logging.snippet` file and
restart Caddy.
