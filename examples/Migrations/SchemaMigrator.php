<?php

declare(strict_types=1);

namespace Examples\Migrations;

use AlfaCode\LetMigrate\Driver\SQLite\SQLiteDriver;
use AlfaCode\LetMigrate\Driver\SQLite\SQLiteGrammar;
use AlfaCode\LetMigrate\DriverRegistry;
use AlfaCode\LetMigrate\LetMigrate;

/**
 * The app's handle on let-migrate: one SQLite database, one migrations folder.
 *
 * Each call builds a fresh engine over the same driver, as a separate deploy
 * would — the batch history lives in the database's let_migrations table, not
 * in this object.
 */
final class SchemaMigrator
{
    private readonly SQLiteDriver $driver;

    /** @param string $database a SQLite file path, or ':memory:' */
    public function __construct(string $database, private readonly string $migrationsDir)
    {
        $this->driver = new SQLiteDriver($database);
    }

    public function engine(): LetMigrate
    {
        return LetMigrate::fromRegistry(
            DriverRegistry::fromDriverAndGrammar('sqlite', $this->driver, new SQLiteGrammar()),
            ['paths' => [$this->migrationsDir]],
        );
    }

    /** @return array<string, array{status: string, batch: int|null}> file => state */
    public function status(): array
    {
        $status = [];
        foreach ($this->engine()->status() as $file => $entry) {
            $status[$file] = ['status' => $entry['status'], 'batch' => $entry['batch']];
        }

        return $status;
    }

    /** @return list<string> the tables that exist right now, without let-migrate's own */
    public function tables(): array
    {
        return array_values(array_diff($this->driver->listTables(), ['let_migrations']));
    }

    public function driver(): SQLiteDriver
    {
        return $this->driver;
    }
}
