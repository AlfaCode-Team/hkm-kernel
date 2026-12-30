# JwtAuth — bearer-token authentication as a security layer

The kernel ships **no** JWT layer — token format, claims and key rotation are a
project decision. This example builds one in ~70 lines on `firebase/php-jwt`
(already a kernel dependency) and plugs it into the SecurityGateway.

**Benefit:** every bad token (missing, expired, forged, tampered, `alg: none`)
is refused with 401 before any module loads; modules never see a JWT, only an
`Identity`.

## What it shows

- `JwtLayer` decodes `$request->bearerToken()` with
  `JWT::decode($token, new Key($secret, 'HS256'))` into
  `Identity::asUser(sub, tid, roles)` via `SecurityVerdict::allowWithIdentity()`.
- Secure by default: every path is protected except the listed public prefixes.
- Expired token → 401 `Token expired.`; wrong key, tampered payload, `alg: none`,
  garbage → 401 `Token invalid.`; no token → 401 `Bearer token missing.`
- The layer never throws (the contract): every php-jwt exception becomes a verdict.
- Roles from the token are checked in the controller (`AccountController::stats`).
  A role check can also be a second layer — see `examples/SecurityGateway`.
- The test pins time with `JWT::$timestamp` and restores it afterwards.

## Files

| File | Role |
|---|---|
| `JwtLayer.php` | the security layer |
| `JwtTokens.php` | mints tokens (what a login endpoint would do) |
| `DemoTokenController.php` | DEMO ONLY: `GET /dev/token` for trying it with curl |
| `Provider.php`, `module.json` | the `account` module: `/account/status` (public), `/account/me`, `/account/stats` |
| `AccountController.php` | reads the identity; `stats` requires the `admin` role |
| `tests/JwtAuthTest.php` | boots a real kernel and sends real bearer tokens |

Wiring:

```php
->withSecurity([
    new JwtLayer(env('JWT_SECRET'), publicPrefixes: ['/account/status']),
])
```

`JWT_SECRET` must be at least 32 bytes for HS256 — php-jwt refuses shorter keys.

## Run

```sh
php vendor/bin/phpunit --testsuite Examples --filter JwtAuth
```

## Run it

```sh
hkm run examples/JwtAuth
# or
php -S 127.0.0.1:8000 -t examples/JwtAuth/app/public examples/JwtAuth/app/public/index.php
```

`app/bootstrap/app.php` adds a **demo-only** route, `GET /dev/token`, that signs
a token for anyone who asks (`DemoTokenController`), so you can try it without a
login. Remove it in a real project. With no `JWT_SECRET` in the environment a
dev-only secret is used.

```sh
curl -i http://127.0.0.1:8000/account/status                 # 200, public
curl -i http://127.0.0.1:8000/account/me                     # 401 Bearer token missing.

TOKEN=$(curl -s "http://127.0.0.1:8000/dev/token?user=alice&tenant=acme" | php -r 'echo json_decode(stream_get_contents(STDIN))->token;')
curl -i -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8000/account/me      # 200, alice @ acme
curl -i -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8000/account/stats   # 403, not an admin

ADMIN=$(curl -s "http://127.0.0.1:8000/dev/token?user=root&role=admin" | php -r 'echo json_decode(stream_get_contents(STDIN))->token;')
curl -i -H "Authorization: Bearer $ADMIN" http://127.0.0.1:8000/account/stats   # 200
curl -i -H "Authorization: Bearer ${TOKEN}x" http://127.0.0.1:8000/account/me   # 401 Token invalid.
```

`example.json` uses two fixed tokens signed with the dev secret (one expires in
2100, one already expired), so its checks do not depend on the clock. They stop
matching if you set your own `JWT_SECRET`.
