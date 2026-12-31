# Configuration

A module ships defaults in `config/*.php`; the project overrides only the keys
it names in its own `config/*.php`; both are compiled once at boot into
`Kernel::config()` and read by dotted key. `module.json` `config[]` declares
the env vars a module needs, checked at boot.

**Why it matters:** a missing or mistyped variable stops the boot with EVERY
problem listed at once — not one restart per variable, and not on the first
request that happens to read it. Overrides never copy a whole file, so they
do not drift from the module's defaults on upgrade.

## Files

| File | Role |
|---|---|
| `Billing/module.json` | `config[]`: `BILLING_API_KEY` required, `BILLING_TIMEOUT` typed `int`, `BILLING_REGION` optional |
| `Billing/config/billing.php` | The module's defaults (the `billing.*` group) |
| `Billing/SettingsController.php` | Gets `Config\Repository` by type-hint |
| `config/billing.php` | The PROJECT's override: maps merge key by key, lists are replaced |
| `.env.example` | The variables; `app/bootstrap/app.php` reads `.env`, then this file |
| `Tests/ConfigTest.php` | Defaults, override rules, injection, boot-time validation |

The module sits in `Billing/` so its `config/` and the project's `config/` are
two different folders, as they are in a real application.

Not in the kernel: a `"default"` for a `config[]` entry. Mark the variable
`"required": false` and put the default in the config file (`env('X', 'default')`).

## Run it

```sh
hkm run examples/Config
# or: php -S 127.0.0.1:8000 -t examples/Config/app/public examples/Config/app/public/index.php
```

```sh
curl http://127.0.0.1:8000/billing/settings
# {"currency":"USD","retries":5,"gateways":["adyen"],"timeout":20,"region":"eu-west"}
```

Then `cp examples/Config/.env.example examples/Config/.env`, set
`BILLING_TIMEOUT=soon`, and request it again: the boot fails naming the variable.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter 'Examples\\Config'
```
