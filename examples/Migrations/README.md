# Migrations — the schema, versioned beside the code

Migration files for [let-migrate](../../modules/let-migrate), run against SQLite:
`run()` applies what is new, `status()` / `pending()` report it, `rollback()`
undoes it, and every `run()` is a numbered batch.

**Benefit:** the database schema lives in the repository next to the code that
needs it, every environment reaches the same shape by running one command, and a
bad release can be undone batch by batch.

## Files

| File | What it shows |
|---|---|
| `migrations/2026_01_05_000001_create_patients_table.php` | release 1: a table with a unique index (`up()` creates, `down()` drops) |
| `migrations/2026_01_05_000002_create_visits_table.php` | release 1: a second table — files run in filename order |
| `migrations/2026_02_10_000001_create_appointments_table.php` | release 2: shipped later, so it lands in batch 2 |
| `SchemaMigrator.php` | the app's handle on let-migrate: one SQLite database, one migrations folder |
| `MigrationsController.php`, `module.json`, `Provider.php` | `GET /migrations` (status + tables), `POST /migrations/run`, `POST /migrations/rollback[?steps=N]` |
| `proj.json`, `app/bootstrap/app.php`, `app/public/index.php` | the runnable project, on `var/app.sqlite` |
| `example.json` | the requests the serve smoke test sends over real HTTP |
| `tests/MigrationsTest.php` | plays out two deploys against an in-memory SQLite database |
| `tests/MigrationsRoutesTest.php` | the HTTP routes through a real kernel |

The test copies each release's files into a scratch migrations folder (what a
deploy does) and builds a fresh engine each time, which proves the batch history
is stored in the database (`let_migrations`), not in the PHP object.

```php
$engine = LetMigrate::fromRegistry(
    DriverRegistry::fromDriverAndGrammar('sqlite', new SQLiteDriver(':memory:'), new SQLiteGrammar()),
    ['paths' => [$migrationsDir]],
);
$engine->run();          // batch 1, 2, …
$engine->status();       // file => ['status' => 'applied'|'pending', 'batch' => …]
$engine->rollback();     // undo the last batch (rollback(steps: 2) for two)
```

In an application you would usually call `LetMigrate::configure([...])` with the
driver settings instead of building the registry by hand.

**Note:** on a database that has never been migrated, call `status()` or `run()`
before `pending()`: `pending()` does not create the tracking table itself and
currently fails with "no such table: let_migrations".

## Run it

```bash
hkm run examples/Migrations
# or, without the hkm launcher:
php -S 127.0.0.1:8000 -t examples/Migrations/app/public examples/Migrations/app/public/index.php
```

```bash
curl localhost:8000/migrations                # all three files pending, no tables
curl -X POST localhost:8000/migrations/run    # "3 migration(s) applied in batch 1."
curl localhost:8000/migrations                # applied, batch 1; tables listed
curl -X POST localhost:8000/migrations/rollback
```

The database is `examples/Migrations/var/app.sqlite`; delete `var/` to start
over. (Running migrations from a public route is for this demo only — a real
deploy runs them from the CLI.)

## Test
```bash
php vendor/bin/phpunit --testsuite Examples --filter Migrations
```

Needs `pdo_sqlite` (the test is skipped without it).
