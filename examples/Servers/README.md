# Servers

A module declares a long-running process in `module.json` `servers[]`; the
kernel runs it with `$kernel->server()->run(name, options, limits)`. The
server loops until `$context->shouldStop()`, which turns true at a memory
ceiling, a lifetime ceiling, when asked, or on SIGTERM (with ext-pcntl).

**Why it matters:** servers are listed without loading their classes, and
every one exits cleanly between units of work so a supervisor can restart a
fresh process — instead of being OOM-killed mid-message.

## Files

| File | Role |
|---|---|
| `module.json` | `servers[]`: `heartbeat`, its class, why it exists, its restart limits; two routes |
| `HeartbeatServer.php` | The loop: options (`interval-ms`, `max-ticks`), a flag (`verbose`), writes ticks to the cache |
| `ServersController.php` | `GET /servers` (from the manifest), `GET /heartbeat` (what the server wrote) |
| `app/server/run.php` | Runs the server in its own process, bounded by limits |
| `tests/ServersTest.php` | Listing, options, memory/lifetime/asked stops, unknown names |

The tests stop the server by limits only — no signals, so they run on Windows too.

## Run it

```sh
hkm run examples/Servers
# or: php -S 127.0.0.1:8000 -t examples/Servers/app/public examples/Servers/app/public/index.php
```

```sh
curl http://127.0.0.1:8000/servers
php examples/Servers/app/server/run.php --seconds=20 --interval-ms=500   # another terminal
curl http://127.0.0.1:8000/heartbeat     # the tick count moves while it runs
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter 'Examples\\Servers'
```
