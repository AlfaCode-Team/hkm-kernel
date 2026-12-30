# Scheduling — cron tasks declared in module.json

A module whose `module.json` `schedule[]` declares two tasks: a nightly **job**
(queued, in its own timezone, guarded against overlap) and an hourly
**command**. The kernel's `Scheduler` decides what is due and dispatches it.

**Benefit:** one crontab line (`hkm schedule:run` every minute) drives every
module's schedule — adding a task is a `module.json` edit, not a server change —
and `withoutOverlapping` makes it safe to run that line on several servers.

## What it shows

- `schedule[]` entries: `at` as a cron expression (`0 2 * * *`) or a macro
  (`@hourly`), `timezone` (`Africa/Nairobi`: 02:00 there is 23:00 UTC),
  `job` + `queue` + `payload`, `command`, `withoutOverlapping` + `expiresAfter`.
- `Scheduler` resolved from the kernel container; `tasks()`, `due($at)`,
  `run($at)` always at an explicit `DateTimeImmutable` — never the wall clock.
- A due job task is **pushed onto the QueuePort** (a worker runs it later); a
  command task runs through the CLI pipeline (`sessions:prune --older-than=30`).
- A second run while the overlap lock is held is **skipped**.
- `CronExpression::parse()`, `isValid()`, `dueAt()`.

## Files

| File | What it shows |
|---|---|
| `module.json` | the `schedule[]` declaration, and routes `GET /schedule`, `POST /schedule/run`, `GET /schedule/cron` |
| `Provider.php` | registers the command the schedule runs |
| `PruneSessionsCommand.php` | the command task's target (an option, a CachePort dependency) |
| `ScheduleController.php` | the scheduler over HTTP, each route taking `?at=<ISO time>` |
| `app/console.php` | the console: `schedule:list`, `schedule:run`, `sessions:prune` |
| `proj.json`, `app/bootstrap/app.php`, `app/public/index.php`, `example.json` | the runnable project and its smoke requests |
| `tests/SchedulingTest.php` | all of the above at fixed moments |

## Run it

```bash
hkm run examples/Scheduling
# or, without the hkm launcher:
php -S 127.0.0.1:8000 -t examples/Scheduling/app/public examples/Scheduling/app/public/index.php
```

```bash
curl "localhost:8000/schedule?at=2026-01-05T23:00:00Z"      # both tasks due
curl "localhost:8000/schedule?at=2026-01-06T02:00:00Z"      # 05:00 in Nairobi: only the hourly one
curl -X POST "localhost:8000/schedule/run?at=2026-01-05T23:00:00Z"   # queued + ran
curl -X POST "localhost:8000/schedule/run?at=2026-01-05T23:00:00Z"   # nightly skipped: lock held
curl "localhost:8000/schedule/cron?expr=*/15%209-17%20*%20*%20mon-fri&at=2026-01-05T09:45:00Z"
```

And from the console (what the one crontab line would call):

```bash
php examples/Scheduling/app/console.php schedule:list
php examples/Scheduling/app/console.php schedule:run
php examples/Scheduling/app/console.php schedule:run --task=reports.nightly
```

The queue and the lock live in `examples/Scheduling/var/`; delete it to start
over (or wait an hour for the lock to expire).

## Test

```bash
php vendor/bin/phpunit --testsuite Examples --filter Scheduling
```
