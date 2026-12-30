# HooksAndFilters — pipeline hooks and route filters

**Feature.** Two ways to add your own stage to the HTTP pipeline. Both are an
`HttpStageContract` (`handle($request, $next)`), and both are registered in
`Provider::boot()`.

- **Hooks**: `$http->hook('after.security' | 'after.load' | 'after.execute', Stage::class, priority: N)`.
  A hook is **global** and runs for every request. A lower priority sits further
  out: it runs first on the way in and last on the way out.
  - `after.security`: runs before routing, so it sees even a 404.
  - `after.load`: the route is matched and `$request->container()` is ready.
  - `after.execute`: wraps the controller. `$next()` returns its Response, which the hook can decorate.
- **Route filters**: `$http->filter('throttle', ThrottleFilter::class)`. A filter
  is **opt-in per route**: `"filters": ["throttle:3,1"]`. Its arguments reach the
  stage as `$request->attribute('filter_args')['throttle']`. `"routeFilters"` in
  module.json applies a filter to every route of that module.
  - `providesFilters` / `requiresFilters` in module.json: a module that uses an
    alias it does not own fails at **boot** when the owner is missing.
  - Strict filters (`ROUTE_STRICT_FILTERS`, on by default): a route that names an
    alias nobody registered stops the pipeline from building, so no request is
    ever served on a half-wired route.

**Benefit.** Cross-cutting behaviour (auth, rate limits, tenancy, headers) is
written once and declared where it applies. Controllers stay plain, and a
missing or misspelled filter is caught at startup, not by a user.

## Files

| Path | Role |
|---|---|
| `Shop/Provider.php` | Registers 4 hooks (two `after.execute`, with priorities 10 and 20) and the `stamp` and `throttle` filters. |
| `Shop/module.json` | `providesFilters`, a module-wide `routeFilters: ["stamp"]`, and `/shop/limited` with `throttle:3,1`. |
| `Shop/*Hook.php`, `Shop/*Filter.php` | The stages. Each one adds a step to the request's `trace` (see `Trace.php`). |
| `Shop/ThrottleFilter.php` | Reads its per-route arguments. It keeps its counts in `CachePort`, because a stage is shared across requests and must hold no state. |
| `Reports/` | `requiresFilters: ["throttle"]`, and `/reports/daily` with `throttle:2,1`. It does not get `stamp`. |
| `app/bootstrap/app.php`, `proj.json` | The served app: Shop and Reports, with the throttle counting in the file cache. |
| `tests/HooksAndFiltersTest.php` | The proof, including the boot failure and the strict-filter failure. |

## Run it

```sh
hkm run examples/HooksAndFilters
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/HooksAndFilters/app/public examples/HooksAndFilters/app/public/index.php
```

Then:

```sh
curl -i http://127.0.0.1:8000/shop/trace       # the order every stage ran in; X-Gate, X-Stamp, X-Controller-Status headers
curl -i http://127.0.0.1:8000/shop/limited     # run it 4 times: X-RateLimit-Remaining 2, 1, 0, then 429
curl -i http://127.0.0.1:8000/reports/daily    # hooks ran, "stamp" did not; throttle:2,1
curl -i http://127.0.0.1:8000/nowhere          # 404, still carries X-Gate: seen
```

The throttle window is one minute. To reset it sooner, delete `var/cache/`.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter HooksAndFilters
```
