# CliCommands — a module adds commands to the console

A module that contributes three console commands, run by the kernel's CLI
pipeline (powered by php-io-cli) with arguments, options and real exit codes.

**Benefit:** a module brings its own operational tooling — imports, repairs,
reports — with the same dependency injection and ports as its HTTP code, and
scripts and CI can rely on the exit codes.

## What it shows

- **Declared in `module.json` `commands[]`**: `greet` — dependency-free, so the
  kernel registers it with no code at all.
- **Registered in `boot()`**: `stock:add` as a class-string (the core container
  autowires `StockLedger` → `CachePort`), and `stock:show` built inside
  `$cli->defer()` (constructed only when the CLI is actually used).
- `addArgument()` (required), `addOption()` (flag `--shout`, value `--times=2`);
  a missing argument, a bad value or a misspelt option → exit **2**; a command
  failure → exit **1**; success → **0**.
- Running a command exactly as the console does: `$kernel->cli()->run(['hkm', 'greet', 'Ada'])`.
- Capturing output in a test: `BufferIO` via `application()->withIO()` plus
  `ob_start()` for components that echo directly — so nothing leaks.

## Files

| File | What it shows |
|---|---|
| `module.json` | `commands[]`, and the route `GET /commands` |
| `Provider.php` | the two `boot()` registration styles |
| `GreetCommand.php` | argument + two options |
| `StockAddCommand.php`, `StockShowCommand.php`, `StockLedger.php` | commands with an injected service; exit codes 0 / 1 / 2 |
| `CommandsController.php` | lists the registered commands over HTTP |
| `app/console.php` | the console entry point: `exit($kernel->cli()->run($argv));` |
| `proj.json`, `app/bootstrap/app.php`, `app/public/index.php`, `example.json` | the runnable project and its smoke requests |
| `Tests/CliCommandsTest.php` | every command and exit code, output captured |

## Run it

```bash
php examples/CliCommands/app/console.php list
php examples/CliCommands/app/console.php greet Ada --shout --times=2
php examples/CliCommands/app/console.php stock:add pen 5
php examples/CliCommands/app/console.php stock:show pen        # pen: 5
php examples/CliCommands/app/console.php stock:show ink; echo $?   # 1
```

The stock count is kept in `examples/CliCommands/var/cache/` between runs. The
command list is also served over HTTP:

```bash
hkm run examples/CliCommands
# or: php -S 127.0.0.1:8000 -t examples/CliCommands/app/public examples/CliCommands/app/public/index.php
curl localhost:8000/commands
```

## Test

```bash
php vendor/bin/phpunit --testsuite Examples --filter CliCommands
```
