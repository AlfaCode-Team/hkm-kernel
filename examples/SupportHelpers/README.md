# Support helpers

The project-layer helpers under `Project\Support`: `Collection`, `Arr`
(dotted access), `Str` (case conversions), `Entity` (fillable/guarded,
casts, dirty tracking, hidden fields, domain events, sealing), `DataCaster`
and `DataConverter` (DB row ⇄ entity).

**Why it matters:** no container, no I/O, no globals — the same code works in
a controller, a job or a script. `fill()` is safe against over-posting by
default, and `toRawArray(onlyChanged: true)` gives an UPDATE only what changed.

## Files

| File | Role |
|---|---|
| `Order.php` | An Entity: `$fillable`, `$guarded`, `$hidden`, `$casts`, events on `place()`/`markPaid()` |
| `OrderPlaced.php`, `OrderPaid.php` | Domain events |
| `HelpersController.php` | `/support/report`, `/support/text`, `/support/order` |
| `tests/SupportHelpersTest.php` | Every helper above (timezone pinned to UTC for date casts) |

Caution: `Collection::groupBy()` treats a string key that is also a PHP
function name (`date`, `count`, …) as a callback.

## Run it

```sh
hkm run examples/SupportHelpers
# or: php -S 127.0.0.1:8000 -t examples/SupportHelpers/app/public examples/SupportHelpers/app/public/index.php
```

```sh
curl http://127.0.0.1:8000/support/report
curl "http://127.0.0.1:8000/support/text?value=Order%20Total"
curl http://127.0.0.1:8000/support/order     # no card_token in the output; events listed
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter SupportHelpers
```
