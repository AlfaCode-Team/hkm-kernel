# Container — the shared CoreContainer and the per-request ModuleContainer

**Feature.** There are two containers. The **CoreContainer** lives as long as
the process. It holds ports and stateless services bound with `withPorts()`
(a `Closure` there is a lazy singleton), and it is **frozen** once the kernel
starts serving. A fresh **ModuleContainer** is built for every request. Modules
register their services in it, it carries the request's `Identity`, and it is
thrown away when the request ends. A constructor parameter written
`?Contract $x = null` gets `null` when the module that provides it is not in the
request's graph.

**Benefit.** Expensive services are built once, and only if something uses them.
Request state (counters, the user, transactions) cannot leak into the next
request. That is what makes a long-running OpenSwoole worker safe.

## Files

| Path | Role |
|---|---|
| `ExchangeRates.php` | An app-lifetime service. The test binds it with `withPorts([ExchangeRates::class => fn() => ...])`. |
| `Shop/` | `example.container.shop`. `RequestTally` is a request-scoped `singleton()`, and `Cart` shares it. `ShopController` autowires the core service, the module services and an optional `?DiscountPolicy`. `WhoAmIController` gets the request `Identity`. |
| `Discounts/` | `example.container.discounts`. Publishes `DiscountPolicy`. It is loaded only for `/shop/discounted/*`, whose route declares `"requires"`. |
| `app/bootstrap/app.php`, `proj.json` | The served app: binds `ExchangeRates` as a lazy `Closure` port. |
| `tests/ContainerTest.php` | The proof. |

## Run it

```sh
hkm run examples/Container
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/Container/app/public examples/Container/app/public/index.php
```

Then:

```sh
curl http://127.0.0.1:8000/shop/quote/1000        # {"usd":1000,"eur":900,"discount":null,"tally":2}
curl http://127.0.0.1:8000/shop/quote/1000        # tally is 2 again: a fresh container per request
curl http://127.0.0.1:8000/shop/discounted/1000   # this route pulls the discounts module in
curl http://127.0.0.1:8000/shop/whoami            # the request Identity (a guest here)
```

Note: `php -S` runs each request in a fresh PHP request, so "built once" only shows across requests under a long-running server. The test proves it.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter Container
```
