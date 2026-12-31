# ModuleGraph — modules, contracts and the dependency graph

**Feature.** Every module declares one `solves` domain and the domains it
`requires` in its `module.json`. It publishes contracts with `bind()` and keeps
internals private with `bindInternal()`. For each request the kernel registers
only the route's module plus its `requires` closure.

**Benefit.** You pay only for the modules a request uses, and no module can
reach into another's internals. A broken graph (duplicate `solves`, a cycle, an
unknown or missing domain) stops `build()` with a `BootFailureException`, so it
never gets as far as a request.

## Files

| Path | Role |
|---|---|
| `Catalog/` | `example.catalog`. Publishes `ProductCatalog` (public `bind()`), keeps `PriceBook` internal (`bindInternal()`). No routes. |
| `Orders/` | `example.orders`. `requires: ["example.catalog"]`, and its controller type-hints `ProductCatalog`. `/orders/peek` tries to reach `PriceBook` and gets a 500. |
| `Reports/` | `example.reports`. Unrelated, so it is never loaded for an orders request. |
| `LoadLog.php` | Records which `register()` calls ran, so the test can prove what was loaded. |
| `app/bootstrap/app.php`, `proj.json` | The served app: the working graph (Catalog, Orders, Reports). |
| `Broken/` | Four modules that must not boot: a duplicate `solves`, a two-module cycle, and an unknown `requires`. |
| `Tests/ModuleGraphTest.php` | The proof. |

## Run it

```sh
hkm run examples/ModuleGraph
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/ModuleGraph/app/public examples/ModuleGraph/app/public/index.php
```

Then:

```sh
curl http://127.0.0.1:8000/orders/quote/pen      # total from the Catalog contract; "loaded": [catalog, orders]
curl http://127.0.0.1:8000/reports               # "loaded": [reports] only
curl -i http://127.0.0.1:8000/orders/quote/zzz   # 404: unknown SKU
curl -i http://127.0.0.1:8000/orders/peek        # 500: Orders may not reach Catalog's internal PriceBook
```

The broken modules under `Broken/` are test-only. They would stop the boot, so the served app wires only the working graph.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter ModuleGraph
```
