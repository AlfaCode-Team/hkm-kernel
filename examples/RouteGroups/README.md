# Route groups

Say once what many routes share: path prefix, name prefix, filters, required
modules, and the host they answer on.

**What it shows**

- Nested groups: `/api` + `/v1` + `/ping` → `/api/v1/ping`, names
  `api.` + `v1.` + `ping` → `api.v1.ping`, filters `audit` then `staff`.
  A filter (from the `Audit` module) writes the filters that ran into an
  `X-Filters` header so you can see the merge.
- A group's `requires` reaches every route inside it: both `/stock` routes get
  the `Inventory` module's `StockContract` injected.
- Host groups, all declaring the same `GET /`:
  `domain: shop.example.test` (exact), `domain: *.example.test` (wildcard),
  `subdomain: shop` (that first label on any domain). The most specific wins:
  exact > wildcard > subdomain. Ungrouped routes answer on every host.

**Why it matters:** one project can serve several brands or an admin
subdomain without forking or repeating itself, and groups are flattened at
boot, so they cost nothing per request.

Note: without an entry point that resolves the host (`route_host`), the router
uses the raw `Host` header, which the client controls. Do not use a host group
as an access control on its own.

## Files

| File | Role |
|---|---|
| `Routes.php` | The project's groups (the `groups` block of a proj.json) |
| `Http/SiteController.php`, `Http/StockController.php` | Project controllers |
| `Inventory/` | Module publishing `StockContract` (no routes of its own) |
| `Audit/` | Module registering the `audit` and `staff` filter aliases |
| `proj.json`, `app/` | The runnable project |
| `Tests/RouteGroupsTest.php` | Prefix/name/filter/requires merging and host precedence |

## Run it

```sh
hkm run examples/RouteGroups
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/RouteGroups/app/public examples/RouteGroups/app/public/index.php
```

Then:

```sh
curl -i http://127.0.0.1:8000/api/v1/ping                       # X-Filters: audit,staff
curl http://127.0.0.1:8000/stock/apple                          # {"sku":"apple","count":12}
curl -H "Host: shop.example.test" http://127.0.0.1:8000/        # {"site":"exact"}
curl -H "Host: news.example.test" http://127.0.0.1:8000/        # {"site":"wildcard"}
curl -H "Host: shop.another-brand.test" http://127.0.0.1:8000/  # {"site":"subdomain"}
curl http://127.0.0.1:8000/                                     # {"site":"shared"}
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter RouteGroups
```
