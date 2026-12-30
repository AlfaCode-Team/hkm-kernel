# Waf — the application firewall layer

`WafLayer` is a kernel security layer that inspects every request — path,
query, selected headers — before any module loads, and refuses known attack
shapes with 403.

**Benefit:** an SQL-injection probe, a path-traversal attempt or a vulnerability
scanner costs a few regex passes and **zero** database statements; the client
learns nothing about which rule fired, the log does.

## What it shows

- SQL injection in the query → 403 `Request blocked.`, and the database was never touched.
- Path traversal (`../../etc/passwd` in a query value, encoded `..` in the path) → 403.
- Scanner probes (`/.env`, `/wp-login.php`, `/.git/config`) → 403.
- `WafMode::Monitor` — the request goes through and `waf.would_block` is logged:
  roll new rules out this way first.
- A custom `WafRuleContract` (`InternalHeaderRule`) added to `WafLayer::defaultRules()`.
- `trustedIps` (IP or CIDR) bypasses the WAF.
- Bans: `banAfter` strikes within `banWindow` seconds ban the IP for `banSeconds`
  — even its clean requests — stored in the bound `CachePort`; tested with an
  injected `ClockPort` (`FrozenClock`), no sleeping.
- `WafLayer` is port-aware: the kernel hands it the `LoggerPort` and `CachePort`
  bound with `withPorts()`.

Bans are off by default on purpose: behind carrier-grade NAT one scanner would
lock out everyone sharing its address. Enable them where clients have their own IPs.

## Files

| File | Role |
|---|---|
| `InternalHeaderRule.php` | a project-specific WAF rule |
| `FileLogger.php` | a tiny `LoggerPort` (JSON lines) so the runnable app can show its log |
| `Provider.php`, `module.json` | the `shop` module: `GET /shop/products?q=` |
| `ProductController.php` | queries with bound parameters (still the real SQLi defence) |
| `tests/WafTest.php` | boots a real kernel with the WAF and attacks it |

Wiring — first in the list, it is the cheapest layer:

```php
->withSecurity([
    new WafLayer(
        rules: [...WafLayer::defaultRules(), new InternalHeaderRule()],
        mode: WafMode::Block,           // WafMode::Monitor while tuning
        trustedIps: ['10.0.0.0/8'],
        banAfter: 5, banWindow: 600, banSeconds: 900,
    ),
    new CsrfTokenLayer(),
])
```

## Run

```sh
php vendor/bin/phpunit --testsuite Examples --filter Waf
```

## Run it

```sh
hkm run examples/Waf
# or
php -S 127.0.0.1:8000 -t examples/Waf/app/public examples/Waf/app/public/index.php
```

`app/bootstrap/app.php` wires real local adapters: SQLite (`var/app.sqlite`,
seeded with two products), `FileCache` (`var/cache/`, strikes and bans) and
`FileLogger` (`var/waf.log`, one JSON line per blocked request).

```sh
curl -i "http://127.0.0.1:8000/shop/products?q=lamp"                                     # 200
curl -i "http://127.0.0.1:8000/shop/products?q=lamp%27%20UNION%20SELECT%20password%20FROM%20users--"  # 403
curl -i "http://127.0.0.1:8000/shop/products?q=..%2F..%2F..%2Fetc%2Fpasswd"              # 403
curl -i http://127.0.0.1:8000/.env                                                       # 403
curl -i -H "X-Internal-Debug: 1" http://127.0.0.1:8000/shop/products                     # 403, custom rule
cat examples/Waf/var/waf.log                                                             # which rule fired
```

Five attacks within 10 minutes ban your IP for 15 minutes — even
`/shop/products?q=lamp` then answers 403. Delete `examples/Waf/var/cache` to
lift the ban. Start the server with `WAF_MODE=monitor` to see Monitor mode:
attacks get through and are logged as `waf.would_block`.
