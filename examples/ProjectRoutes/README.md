# Project routes

Thin project endpoints beside the modules: they load only what they ask for,
and can replace a module's page.

**What it shows**

- A project route (`withRoutes`, or `routes` in proj.json) loads NO module by
  default: `/ping` never runs the products module's `register()` (the test
  counts the calls).
- `requires: ['example.products']` on a route injects that module's contract
  (`ProductsContract`) into the project controller, for that route only. The
  same controller on a route without `requires` cannot be built (500).
- A project route with the same METHOD + path as a module route
  (`GET /products`) replaces it; the module's other routes (`/products/{id}`)
  still answer, and the route keeps the module's name `products.index`, so
  links built by name follow it.
- A `requires` naming an unknown module domain fails the boot.

**Why it matters:** project glue never pays for modules it does not use, its
dependencies are visible in the route table, and a plugin page can be
customised without forking the plugin.

## Files

| File | Role |
|---|---|
| `Routes.php` | The project's routes |
| `Http/` | Project controllers (ping, dashboard, the replacement products page) |
| `Products/` | The module: contract, implementation, its own controller |
| `proj.json`, `app/` | The runnable project |
| `tests/ProjectRoutesTest.php` | Loading, requires, override, boot failure |

## Run it

```sh
hkm run examples/ProjectRoutes
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/ProjectRoutes/app/public examples/ProjectRoutes/app/public/index.php
```

Then:

```sh
curl http://127.0.0.1:8000/ping         # {"pong":true}: no module loaded
curl http://127.0.0.1:8000/dashboard    # {"productCount":2}: requires example.products
curl http://127.0.0.1:8000/products     # {"source":"project",…}: the override
curl http://127.0.0.1:8000/products/2   # {"source":"module","id":2}: untouched
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter ProjectRoutes
```
