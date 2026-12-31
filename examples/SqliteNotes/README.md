# SqliteNotes — a module on a real database

A small notes API (create, list, read, update, delete, upsert) backed by a real
SQLite database through the kernel's `DatabasePort`.

**Benefit:** the module only knows `DatabasePort` and `TransactionManager`, so the
same code runs on SQLite, MySQL or Postgres by changing one port binding — and a
write that fails half-way is rolled back as a whole.

## Files

| File | What it shows |
|---|---|
| `module.json` | the routes: `POST /notes` (201), `GET /notes`, `GET/PUT/DELETE /notes/{id:num}` (404 when missing, 204 on delete), `PUT /notes/by-slug/{slug:slug}` (upsert) |
| `Provider.php` | binds the repository (internal) and the service; `TransactionManager` comes from the kernel |
| `NoteController.php` | HTTP in, HTTP out; 422 for a missing field |
| `NoteService.php` | the transaction boundary: a note and its tags are saved together or not at all |
| `NoteRepository.php` | the only SQL, through `DatabasePort` (incl. the portable `upsert()`) |
| `NotesSchema.php` | creates the two tables if missing, on first use (a real app would use migrations — see `../Migrations`) |
| `proj.json`, `app/bootstrap/app.php`, `app/public/index.php` | the runnable project: the module on a SQLite file in `var/` |
| `example.json` | the requests the serve smoke test sends over real HTTP |
| `Tests/SqliteNotesTest.php` | binds `new Project\Infrastructure\PdoDatabase('sqlite::memory:')` as the `DatabasePort` and checks every result in SQLite itself |

The rollback test creates a note whose second tag breaks a `CHECK` constraint:
the note row was already inserted, and afterwards SQLite has no trace of it.

## Run it

```bash
hkm run examples/SqliteNotes
# or, without the hkm launcher:
php -S 127.0.0.1:8000 -t examples/SqliteNotes/app/public examples/SqliteNotes/app/public/index.php
```

The served app stores its notes in `examples/SqliteNotes/var/app.sqlite`
(created, with its tables, on the first request; delete `var/` to start over).

```bash
curl -i -X POST localhost:8000/notes -H "Content-Type: application/json" \
     -d "{\"slug\":\"first\",\"title\":\"First note\",\"tags\":[\"demo\"]}"
curl localhost:8000/notes
curl localhost:8000/notes/1
curl -X PUT localhost:8000/notes/1 -H "Content-Type: application/json" -d "{\"title\":\"Edited\"}"
curl -X PUT localhost:8000/notes/by-slug/readme -H "Content-Type: application/json" -d "{\"title\":\"Read me\"}"
curl -i -X DELETE localhost:8000/notes/1
# rolled back: the second tag is over 20 characters, so the note is not kept either
curl -i -X POST localhost:8000/notes -H "Content-Type: application/json" \
     -d "{\"slug\":\"doomed\",\"title\":\"x\",\"tags\":[\"ok\",\"aaaaaaaaaaaaaaaaaaaaaaaaa\"]}"
```

## Test
```bash
php vendor/bin/phpunit --testsuite Examples --filter SqliteNotes
```

Needs `pdo_sqlite` (the test is skipped without it). The database lives in
memory, so nothing is written to disk on any platform.
