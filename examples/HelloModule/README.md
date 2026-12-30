# Hello module

The smallest working HKM application: one module, one service, two routes.

**What it shows**

- A module is a folder with a `module.json` (what it is, its routes) beside a
  `Provider.php` (how its services are built).
- The router checks route parameters before your code runs: `{name:alpha}`
  answers `/hello/Ada` and turns `/hello/42` into a 404 by itself.
- The controller's constructor is autowired from the module's container.
- Every response carries an `X-Correlation-ID` header for tracing a request
  through logs.

**Why it matters:** a module is loaded only for a request whose route belongs
to it, so an application with 50 modules still builds one module's services
per request.

## Files

| File | Role |
|---|---|
| `module.json` | Identity (`solves: example.hello`), route prefix, routes |
| `Provider.php` | Binds `Greeter` in the module's container |
| `HelloController.php` | The two actions |
| `Greeter.php` | The service |
| `proj.json` | Marks the folder as a project for `hkm run` |
| `app/bootstrap/app.php` | Builds the kernel: modules, ports, security |
| `app/public/index.php` | The front controller |
| `tests/HelloModuleTest.php` | Boots a real kernel and checks every behaviour above |

## Run it

```sh
hkm run examples/HelloModule
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/HelloModule/app/public examples/HelloModule/app/public/index.php
```

Then:

```sh
curl http://127.0.0.1:8000/hello          # {"message":"Hello, world!"}
curl http://127.0.0.1:8000/hello/Ada      # {"message":"Hello, Ada!"}
curl -i http://127.0.0.1:8000/hello/42    # 404: digits are not {name:alpha}
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter HelloModule
```
