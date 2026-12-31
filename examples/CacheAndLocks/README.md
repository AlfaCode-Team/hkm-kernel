# Cache and locks

`CachePort` — get/set/has/delete, `remember`, `increment`, `deletePattern`,
`flush`, TTLs — and its locks: one owner at a time, released by owner token,
`block()` with a timeout.

**Why it matters:** code depends on the port, not the adapter. The test runs
every assertion twice, on `FileCache` (shared by every process on a host) and
on `InMemoryCache` (this process only), without one line knowing which. A
Redis adapter would be a third row.

## Files

| File | Role |
|---|---|
| `ReportCache.php` | Service code that knows only `CachePort`: `remember()` and a lock around a rebuild |
| `CacheController.php` | The routes below |
| `module.json`, `Provider.php` | The module (routes under `/cache`) |
| `proj.json`, `app/bootstrap/app.php`, `app/public/index.php` | The runnable project (FileCache under `var/cache`) |
| `Tests/CacheAndLocksTest.php` | Every cache and lock behaviour, on both adapters |
| `Tests/CacheRoutesTest.php` | The routes, through a real kernel |

Not shown: a lock's own TTL running out (it needs a real wait of 2s+). A
cache entry's expiry is shown without waiting, by storing it with a negative TTL.

## Run it

```sh
hkm run examples/CacheAndLocks
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/CacheAndLocks/app/public examples/CacheAndLocks/app/public/index.php
```

```sh
curl http://127.0.0.1:8000/cache/hits     # {"hits":1}, then 2, 3… — survives between requests
curl http://127.0.0.1:8000/cache/report   # "fromCache":false the first time, true after
curl http://127.0.0.1:8000/cache/lock     # acquired, a second owner refused, released by token
curl http://127.0.0.1:8000/cache/flush    # start over
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter CacheAndLocks
```
