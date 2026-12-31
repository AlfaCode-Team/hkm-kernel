# Observability

Bind a `MetricsPort` and a `TracerPort` and every request is measured by the
kernel: `http.server.requests` and `http.server.duration` labelled
`method`/`route`/`status`, and a root span per request. An inbound W3C
`traceparent` is continued; `X-Correlation-ID` is kept or minted and echoed.

**Why it matters:** nothing to add per module. The route label is the
TEMPLATE (`GET /orders/{id:num}`), so a million orders are one time series;
404s are labelled `unmatched`; requests denied by security are still counted,
because the stage sits outside the gateway.

## Files

| File | Role |
|---|---|
| `OrderController.php` | Injects `TracerPort` for a child span; returns the `traceparent` to forward |
| `MetricsController.php` | `GET /metrics`: counts per route template and status |
| `FileMetrics.php` | MetricsPort writing to `var/metrics.jsonl` (used when served) |
| `MemoryMetrics.php`, `MemoryTracer.php`, `MemorySpan.php` | In-memory adapters for the tests |
| `ApiKeyLayer.php` | A tiny security layer, to show denied requests are counted |
| `Tests/ObservabilityTest.php`, `Tests/FileMetricsTest.php` | All of the above |

Note: with no TracerPort bound the kernel traces through a shared no-op, but
it does not put that no-op in the container — a module that injects
`TracerPort` needs one bound (`NullTracer::instance()`).

## Run it

```sh
hkm run examples/Observability
# or: php -S 127.0.0.1:8000 -t examples/Observability/app/public examples/Observability/app/public/index.php
```

```sh
curl http://127.0.0.1:8000/orders/7
curl -H "traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01" http://127.0.0.1:8000/orders/8
curl -i -H "X-Correlation-ID: abc-123" http://127.0.0.1:8000/orders/9
curl http://127.0.0.1:8000/nowhere
curl http://127.0.0.1:8000/metrics   # {"requests":{"GET /orders/{id:num} 200":3,"unmatched 404":1}}
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter Observability
```
