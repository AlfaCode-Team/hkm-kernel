# RouteLabels — audit, metric and emits, declared on the route

**Feature.** A route in module.json can carry three labels:

```json
{ "method": "POST", "path": "", "handler": "...@create",
  "audit": "invoice.create", "metric": ["invoices.created", "invoices.total"], "emits": "invoice.created" }
```

After the handler succeeds, the kernel's `RouteLabelStage` hands each label to
whichever sink is installed:

- `audit` goes to the `AuditLabelSink` bound in a module container. The sink is
  called with the action name plus the method, the route template, the status,
  the correlation id and each `param.<name>`.
- `metric` goes to the object on the request's `usage` attribute (anything with
  `count(string $metric, int $by)`). An `after.execute` hook installs it.
- `emits` is published on the `EventBus` as a `RouteEmittedEvent` named after
  the label. Each event must also be listed in the module's `emits[]`.

Labels are **only** applied for a status below 400 that is not a HEAD request.
A refusal, a 4xx or 5xx, or a HEAD probe did not do the thing the label names.
A sink that is not installed does nothing. A sink that **throws** is caught and
logged, so the response is unchanged. A malformed label name fails the boot.

**Benefit.** Auditing, usage metering and integration events are declared next
to the route, not hand-coded in every controller, so they cannot be forgotten
on one endpoint or recorded for work that never happened.

## Files

| Path | Role |
|---|---|
| `module.json` | The labelled routes, `emits: ["invoice.created"]`, and the unlabelled `/invoices/ledger`. |
| `Provider.php` | Binds `AuditLabelSink` with a public `bind()`, hooks `UsageHook` into `after.execute`, and subscribes the listener. |
| `AuditTrail.php` | The audit sink. It throws for `invoice.void` on purpose. |
| `UsageHook.php`, `UsageCounter.php` | The metric sink, installed as the `usage` attribute. |
| `InvoiceCreatedListener.php` | Receives the `RouteEmittedEvent`. |
| `Ledger.php` | Where the sinks write, in `CachePort`. |
| `InvoiceController.php` | Business code with no audit, metric or event code in it. |
| `app/bootstrap/app.php`, `proj.json` | The served app. Its sinks write to the file cache under `var/`. |
| `Tests/RouteLabelsTest.php` | The proof. |

## Run it

```sh
hkm run examples/RouteLabels
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/RouteLabels/app/public examples/RouteLabels/app/public/index.php
```

Then:

```sh
curl -i -X POST -H "Content-Type: application/json" -d '{"amount":2500}' http://127.0.0.1:8000/invoices  # 201: audited, counted, emitted
curl -i -X POST -H "Content-Type: application/json" -d '{"amount":0}' http://127.0.0.1:8000/invoices     # 422: nothing recorded
curl -i http://127.0.0.1:8000/invoices/42             # audited with param.id = 42
curl -I http://127.0.0.1:8000/invoices/42             # HEAD: nothing recorded
curl -i -X POST http://127.0.0.1:8000/invoices/7/void # 200 even though the audit sink throws
curl http://127.0.0.1:8000/invoices/ledger            # what the sinks recorded
```

Delete `var/cache/` to start the ledger again.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter RouteLabels
```
