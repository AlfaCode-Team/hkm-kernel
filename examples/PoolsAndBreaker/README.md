# Pools and circuit breaker

`AlfacodeTeam\Pools`: a `Pool` hands out at most `size` resources, creates
them lazily and reuses them (`use()` returns them even when the callback
throws); a `Group` borrows from several pools at once.
`AlfacodeTeam\CircuitBreaker`: after `threshold` failures the circuit OPENS
and callers get `CircuitOpenException` (with `retryAfter`) without the
dependency being called; after the cool-down ONE trial call decides; and
`failingOn()` keeps expected errors (a declined card) from tripping it.

**Why it matters:** a dead dependency costs a fast refusal instead of a slow
timeout per request, and recovers by a trickle, not a stampede.

## Files

| File | Role |
|---|---|
| `ResilienceController.php` | `/pool/demo`, `/breaker/call?fail=down|declined`, `/breaker/reset` |
| `CacheStateStore.php` | The breaker's `StateStore` over `CachePort`, so the circuit is shared by every request/process |
| `PaymentGateway.php`, `GatewayDown.php`, `CardDeclined.php` | A fake dependency and its two kinds of failure |
| `Tests/PoolsAndBreakerTest.php` | Pool and breaker with an injected clock (no sleeping), then the routes |

Pools use the `Stack` adapter explicitly: plain PHP, never blocking. The
`Coroutine` adapter is for OpenSwoole and is not shown.

## Run it

```sh
hkm run examples/PoolsAndBreaker
# or: php -S 127.0.0.1:8000 -t examples/PoolsAndBreaker/app/public examples/PoolsAndBreaker/app/public/index.php
```

```sh
curl http://127.0.0.1:8000/pool/demo
curl "http://127.0.0.1:8000/breaker/call?fail=declined"   # 402, circuit stays closed
curl "http://127.0.0.1:8000/breaker/call?fail=down"       # 502 ×3 → "state":"open"
curl http://127.0.0.1:8000/breaker/call                   # 503, "gatewayCalled":false
curl http://127.0.0.1:8000/breaker/reset                  # operator escape hatch
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter PoolsAndBreaker
```
