# ErrorHandling — exceptions in, one JSON envelope out

**Feature.** Controllers and services just **throw**. `ErrorStage` maps each
exception to an HTTP status and one envelope:

```json
{"error": {"code": "...", "message": "...", "requestId": "...", "fields": {}}}
```

| Thrown | Status | `code` | Message | Severity |
|---|---|---|---|---|
| `ValidationException(['name' => ...])` | 422 | `validation_failed` (+ `fields`) | shown | info |
| `ServiceException(..., layer: 'pharmacy')` | 422 | the layer | shown | warning |
| your exception `implements HttpStatusAware` | its own (409 here) | the layer | shown, because it extends `ServiceException` | warning |
| `SecurityException(..., code: 403)` | 401, 403 or 429 from `code`, otherwise 403 | the layer | shown | warning |
| `GatewayException` | 502 | the layer | **masked** | critical |
| any other `\Throwable` | 500 | `server_error` | **masked** unless `APP_DEBUG` | critical |

Every failure also goes to the **ErrorPipeline** as an `ErrorContext` (class,
message, severity, layer, context, correlation id, request, trace). Its `rules()`
decide which notifiers run for each severity. The `fallback()` notifier always
runs.

**Benefit.** No try/catch or hand-built error JSON in your code. Clients get a
stable shape with the right status, and internal details (hosts, DSNs) never
reach them. Every error response carries a `requestId` that matches the
`X-Correlation-ID` header and the notifier's record, so one id links what the
client saw to what on-call sees.

## Files

| Path | Role |
|---|---|
| `WardController.php` | One action per exception type. Each action only throws. |
| `BedTakenException.php` | A custom exception that picks its own status (409) through `HttpStatusAware`. |
| `OnCallPager.php` | A custom `NotifierContract`. It keeps each `ErrorContext` in memory, or appends it as a JSON line to a file. |
| `Provider.php`, `module.json` | `example.errors`. The routes live under `/api/ward`, so errors are always JSON, even with `APP_DEBUG` on. |
| `app/bootstrap/app.php` | `withErrorPipeline(ErrorPipeline::notifiers([...])->fallback(...)->rules([...]))` |
| `Tests/ErrorHandlingTest.php` | The proof. |

## Run it

```sh
hkm run examples/ErrorHandling
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/ErrorHandling/app/public examples/ErrorHandling/app/public/index.php
```

Then:

```sh
curl -i -X POST -H "Content-Type: application/json" -d '{"name":""}' http://127.0.0.1:8000/api/ward/admit   # 422 + fields
curl -i -X POST -H "Content-Type: application/json" -d '{"name":"Ada"}' http://127.0.0.1:8000/api/ward/admit # 201
curl -i http://127.0.0.1:8000/api/ward/dispense      # 422 {"code":"pharmacy",...}
curl -i http://127.0.0.1:8000/api/ward/beds/7/book   # 409
curl -i http://127.0.0.1:8000/api/ward/records       # 403
curl -i http://127.0.0.1:8000/api/ward/lab           # 502, message masked
curl -i -H "X-Correlation-ID: trace-1" http://127.0.0.1:8000/api/ward/crash   # 500, requestId "trace-1"
```

Then read `examples/ErrorHandling/var/logs/pages.log` (one line per warning or
critical error) and `var/logs/errors.log` (the fallback, which gets every error).
Start the server with `APP_DEBUG=true` to see the real message for `/crash`.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter ErrorHandling
```
