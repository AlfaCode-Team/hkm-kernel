# Jobs — background work through the worker

A reports module whose HTTP routes only **queue** work (answering 202 at once)
and whose jobs run later in a worker process: `$kernel->workerLoop()->run()`.

**Benefit:** slow or unreliable work never holds a web request open, a failing
job is retried with the backoff it declares, and with a worker secret nobody who
can write to the queue can make the worker run something it did not produce.

## What it shows

- Jobs declared once, in `module.json` `jobs[]` (name, handler, queue, `retry`
  max + strategy + base): the worker resolves a job name to its `handler` and
  its retry budget and backoff through the compiled `jobs[]`. (`$worker->job()`
  in `boot()` maps a job that module.json does not declare.)
- A controller pushing to `QueuePort` by job name.
- `workerLoop()->run(maxIterations: N, queue: 'reports')` — always bounded here,
  so no run waits, sleeps or depends on signals.
- Each job is built in its module's container: `ReportStore` (bound in
  `register()`) is autowired into the job just like into a controller — the jobs
  themselves need no binding.
- `JobResult::success()`; a throwing job is `release()`d with its declared delay
  (linear, base 30 → 30s before run 2, 60s before run 3); on its last run
  (`retry.max` 3) `failed()` runs and the job goes to the queue's `fail()` —
  the dead-letter store — instead of being retried or deleted.
- Signed payloads: `withWorkerSecret()` on the kernel, and a queue adapter that
  stamps `JobPayload::sign()` at push time (`Tests/SigningQueue.php`). A tampered
  or unsigned envelope is refused and sent to the queue's `fail()` (dead letter).

## Files

| File | What it shows |
|---|---|
| `module.json` | routes `GET /reports`, `POST /reports`, `POST /reports/flaky`; `jobs[]` with retry |
| `Provider.php` | binds `ReportStore`; the jobs are autowired and come from `module.json` |
| `ReportController.php` | queues the work and answers 202 |
| `BuildReport.php` | a job that succeeds |
| `FlakyExport.php` | a job that always throws, and records itself in `failed()` |
| `ReportStore.php` | where results go (SQLite table, created on first use) |
| `app/worker/run.php` | the worker process |
| `proj.json`, `app/bootstrap/app.php`, `app/public/index.php`, `example.json` | the runnable project and its smoke requests |
| `Tests/JobsTest.php`, `Tests/SigningQueue.php` | the worker end to end, on an in-memory signing queue |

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

A job that runs out of attempts ends up in `reports.failed.jsonl`, where an
operator can see it with the error that killed it.

## Test

```bash
php vendor/bin/phpunit --testsuite Examples --filter Jobs
```

Needs `pdo_sqlite` (the test is skipped without it).
