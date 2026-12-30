# Jobs — background work through the worker

A reports module whose HTTP routes only **queue** work (answering 202 at once)
and whose jobs run later in a worker process: `$kernel->workerLoop()->run()`.

**Benefit:** slow or unreliable work never holds a web request open, a failing
job is retried with the backoff it declares, and with a worker secret nobody who
can write to the queue can make the worker run something it did not produce.

## What it shows

- Jobs declared in `module.json` `jobs[]` (name, handler, queue, `retry`
  strategy + base) **and** mapped name → class with `$worker->job()` in
  `boot()` — the worker resolves the class through `WorkerPipeline`, the retry
  strategy through the compiled `jobs[]`.
- A controller pushing to `QueuePort` by job name.
- `workerLoop()->run(maxIterations: N, queue: 'reports')` — always bounded here,
  so no run waits, sleeps or depends on signals.
- Each job is built in its module's container: `ReportStore` (bound in
  `register()`) is injected into the job just like into a controller. Jobs with
  constructor arguments are bound in `register()`: the worker only builds a job
  from the container when it is bound there.
- `JobResult::success()`; a throwing job is `release()`d with its declared delay
  (linear, base 30 → 60s before attempt 2, 90s before attempt 3); on its last
  attempt `failed()` runs and the job is not retried again.
- Signed payloads: `withWorkerSecret()` on the kernel, and a queue adapter that
  stamps `JobPayload::sign()` at push time (`tests/SigningQueue.php`). A tampered
  or unsigned envelope is refused and sent to the queue's `fail()` (dead letter).

## Files

| File | What it shows |
|---|---|
| `module.json` | routes `GET /reports`, `POST /reports`, `POST /reports/flaky`; `jobs[]` with retry |
| `Provider.php` | binds `ReportStore` and the jobs; maps job names in `boot()` |
| `ReportController.php` | queues the work and answers 202 |
| `BuildReport.php` | a job that succeeds |
| `FlakyExport.php` | a job that always throws, and records itself in `failed()` |
| `ReportStore.php` | where results go (SQLite table, created on first use) |
| `app/worker/run.php` | the worker process |
| `proj.json`, `app/bootstrap/app.php`, `app/public/index.php`, `example.json` | the runnable project and its smoke requests |
| `tests/JobsTest.php`, `tests/SigningQueue.php` | the worker end to end, on an in-memory signing queue |

## Run it

```bash
hkm run examples/Jobs
# or, without the hkm launcher:
php -S 127.0.0.1:8000 -t examples/Jobs/app/public examples/Jobs/app/public/index.php
```

```bash
curl -X POST localhost:8000/reports -H "Content-Type: application/json" -d "{\"name\":\"january\"}"
curl -X POST localhost:8000/reports/flaky
curl localhost:8000/reports                     # "queued": 2, no reports yet

php examples/Jobs/app/worker/run.php            # in a second terminal: runs what is queued

curl localhost:8000/reports                     # january built; the flaky one waits 30s to retry
```

Run the worker again after the backoff to see the next attempt. The queue is
`examples/Jobs/var/queue/reports.jsonl`, errors are logged in `var/logs/`;
delete `var/` to start over.

**Known gaps (reported to the kernel):** a job that runs out of attempts gets its
`failed()` call but is then acknowledged, so the queue's dead-letter (`fail()`,
`reports.failed.jsonl` for FileQueue) is only used for refused payloads; and
`retry.max` in `jobs[]` is compiled but the attempt limit actually used is the
queue adapter's `maxAttempts` (3 for FileQueue).

## Test

```bash
php vendor/bin/phpunit --testsuite Examples --filter Jobs
```

Needs `pdo_sqlite` (the test is skipped without it).
