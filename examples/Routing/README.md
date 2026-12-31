# Routing

How a URL becomes a controller call, and everything the router checks first.

**What it shows**

- Typed parameters: `{id:num}`, `{name:alpha}`, `{slug:slug}`, `{id:uuid}`,
  `{dir:enum(asc|desc)}`. A value of the wrong shape is a 404 before any of
  your code runs.
- An optional parameter `{year:num?}`: `/catalog/archive` and
  `/catalog/archive/2026` are one route; the omitted value arrives as `''`.
- `{file:path}` crosses `/` but never yields a `..`, even percent-encoded:
  safe for anything that reaches a filesystem.
- The module's `routePrefix` (`/catalog`) is put in front of every route.
- A static route (`/items/latest`) beats a dynamic one (`/items/{id}`),
  whatever the declaration order.
- HEAD is served by the GET route, with no body.
- `ROUTE_METHOD_NOT_ALLOWED=true`: a wrong method is a 405 with an `Allow`
  header (default: a 404, which does not confirm the path exists).
- `ROUTE_TRAILING_SLASH`: `strict` (default), `ignore`, or `redirect` (301 to
  the canonical URL).

**Why it matters:** input shape is enforced once, in module.json, instead of
re-checked (or forgotten) in every controller. All of it is compiled at boot.

## Files

| File | Role |
|---|---|
| `module.json` | Prefix and every route, with its parameter types |
| `Provider.php` | The module; it binds nothing |
| `CatalogController.php` | Actions that echo what the router passed them |
| `proj.json`, `app/` | The runnable project (serves with 405 + trailing-slash redirect ON) |
| `Tests/RoutingTest.php` | Every rule above, through the real pipeline |

## Run it

```sh
hkm run examples/Routing
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/Routing/app/public examples/Routing/app/public/index.php
```

Then:

```sh
curl http://127.0.0.1:8000/catalog/products/42        # {"route":"product","id":"42"}
curl -i http://127.0.0.1:8000/catalog/products/abc    # 404: not {id:num}
curl http://127.0.0.1:8000/catalog/sorted/desc        # enum(asc|desc)
curl http://127.0.0.1:8000/catalog/archive            # optional {year?} left out
curl http://127.0.0.1:8000/catalog/files/manuals/2026/setup.pdf
curl http://127.0.0.1:8000/catalog/items/latest       # the static route wins
curl -I http://127.0.0.1:8000/catalog/products/42     # HEAD: headers, no body
curl -i -X DELETE http://127.0.0.1:8000/catalog       # 405, Allow: GET, POST, HEAD
curl -i http://127.0.0.1:8000/catalog/                # 301 to /catalog
```

The served app turns 405 and the redirect on in `app/bootstrap/app.php`; set
`ROUTE_METHOD_NOT_ALLOWED=false` or `ROUTE_TRAILING_SLASH=strict|ignore` in the
environment to see the other behaviours.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter Routing
```
