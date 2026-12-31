# File queue

`QueuePort` through `FileQueue`: `push`, `later`, `size`, `pop` (which
reserves), `ack`, `release` (attempts + 1), `fail` (dead-letter queue
`<queue>.failed`), and the kernel's worker running jobs declared in
`module.json`.

**Why it matters:** the queue is plain files, so a web request can push and a
separate worker process can pop with nothing to install. Swapping to Redis is
a port binding; the jobs and controllers do not change.

## Files

| File | Role |
|---|---|
| `module.json` | Routes, and `jobs[]`: job names → classes, `receipts.flaky` with a fixed 1s retry |
| `Provider.php` | Binds the `Outbox`; the jobs are autowired and found through `module.json` |
| `SendReceiptJob.php`, `FlakyJob.php` | A job that succeeds, one that always throws |
| `Outbox.php` | Where "sent" receipts are recorded (in the CachePort, visible across processes) |
| `ReceiptController.php` | Pushes jobs; shows what is waiting and what was done |
| `app/worker/run.php` | The worker process, bounded by `maxIterations` |
| `Tests/FileQueueTest.php` | The port by hand, then the kernel worker over it |

When a job throws on its LAST attempt (`retry.max`, 3 unless declared), the
worker calls its `failed()` hook and then `fail()`s it, so it is moved to
`<queue>.failed` for an operator (see
`test_an_exhausted_job_runs_its_failed_hook_and_is_dead_lettered`).

## Run it

```sh
hkm run examples/FileQueue
# or: php -S 127.0.0.1:8000 -t examples/FileQueue/app/public examples/FileQueue/app/public/index.php
```

```sh
curl -X POST "http://127.0.0.1:8000/receipts?to=ada@example.test"   # 202 {"queued":"…"}
curl -X POST  http://127.0.0.1:8000/receipts/flaky                  # a job that will fail
curl http://127.0.0.1:8000/receipts                                 # {"waiting":2,…,"sent":[]}
php examples/FileQueue/app/worker/run.php                           # in another terminal
curl http://127.0.0.1:8000/receipts                                 # "sent":["ada@example.test"]; the flaky one is back with attempts+1
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter FileQueue
```
