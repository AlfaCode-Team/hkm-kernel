<?php

declare(strict_types=1);

namespace Examples\Migrations\Tests;

use AlfaCode\LetMigrate\Driver\SQLite\SQLiteDriver;
use AlfaCode\LetMigrate\Driver\SQLite\SQLiteGrammar;
use AlfaCode\LetMigrate\DriverRegistry;
use AlfaCode\LetMigrate\LetMigrate;
use PHPUnit\Framework\TestCase;

/**
 * let-migrate on an in-memory SQLite database. No kernel boot is needed: the
 * migration engine is a standalone library the kernel ships alongside.
 *
 * The test plays out two releases. Each release copies its migration files into
 * the app's migrations folder (a scratch directory) and runs the engine, just as
 * a deploy would.
 */
final class MigrationsTest extends TestCase
{
    private const RELEASE_1 = [
        '2026_01_05_000001_create_patients_table.php',
        '2026_01_05_000002_create_visits_table.php',
    ];
    private const RELEASE_2 = [
        '2026_02_10_000001_create_appointments_table.php',
    ];

    private SQLiteDriver $driver;
    private string $dir;

    protected function setUp(): void
    {
        if (!extension_loaded('pdo_sqlite')) {
            self::markTestSkipped('pdo_sqlite is not installed.');
        }

        // ':memory:' keeps the database off disk; only the copied migration
        // files are, and tearDown removes them.
        $this->driver = new SQLiteDriver(':memory:');
        $this->dir    = sys_get_temp_dir() . '/hkm-example-migrations-' . bin2hex(random_bytes(6));
        mkdir($this->dir, 0775, true);
    }

    protected function tearDown(): void
    {
        foreach (glob($this->dir . '/*.php') ?: [] as $file) {
            unlink($file);
        }
        @rmdir($this->dir);
    }

    public function test_run_creates_every_table_of_the_release(): void
    {
        $this->ship(self::RELEASE_1);

        $result = $this->engine()->run();

        self::assertSame(2, $result->appliedCount());
        self::assertSame(1, $result->batch);
        self::assertTrue($this->driver->tableExists('patients'));
        self::assertTrue($this->driver->tableExists('visits'));
        self::assertSame(['created_at', 'email', 'id', 'name', 'updated_at'], $this->columns('patients'));
    }

    public function test_the_migrated_schema_is_a_real_working_table(): void
    {
        $this->ship(self::RELEASE_1);
        $this->engine()->run();

        $this->driver->insert('patients', ['name' => 'Ada', 'email' => 'ada@example.test']);

        self::assertSame('Ada', $this->driver->fetchOne('SELECT name FROM patients')['name']);
    }

    public function test_status_and_pending_show_what_has_and_has_not_run(): void
    {
        $this->ship(self::RELEASE_1);
        $engine = $this->engine();

        // status() before the first run: every file is known and none applied.
        // (It is asked first on purpose: status() creates the tracking table,
        // and pending() on a never-migrated database does not — see README.)
        $before = $engine->status();
        self::assertSame(['pending', 'pending'], array_column($before, 'status'));
        self::assertCount(2, $engine->pending());

        $engine->run();

        self::assertSame([], $this->engine()->pending());
        foreach ($this->engine()->status() as $file => $entry) {
            self::assertSame('applied', $entry['status'], $file);
            self::assertSame(1, $entry['batch'], $file);
        }
    }

    public function test_running_again_with_nothing_new_is_a_no_op(): void
    {
        $this->ship(self::RELEASE_1);
        $this->engine()->run();

        $again = $this->engine()->run();

        self::assertTrue($again->isEmpty());
        self::assertSame('Nothing to migrate.', $again->summary());
    }

    /** Each run() is a batch, so each release can be undone on its own. */
    public function test_a_later_release_is_its_own_batch(): void
    {
        $this->ship(self::RELEASE_1);
        $this->engine()->run();

        $this->ship(self::RELEASE_2);
        self::assertCount(1, $this->engine()->pending(), 'only the new file is pending');

        $result = $this->engine()->run();

        self::assertSame(1, $result->appliedCount());
        self::assertSame(2, $result->batch);
        self::assertTrue($this->driver->tableExists('appointments'));
    }

    public function test_rollback_undoes_only_the_last_batch(): void
    {
        $this->ship(self::RELEASE_1);
        $this->engine()->run();
        $this->ship(self::RELEASE_2);
        $this->engine()->run();

        $result = $this->engine()->rollback();

        self::assertSame(1, $result->rolledBackCount());
        self::assertFalse($this->driver->tableExists('appointments'));
        self::assertTrue($this->driver->tableExists('patients'), 'release 1 must survive');

        $status = $this->engine()->status();
        self::assertSame('pending', $status[$this->key(self::RELEASE_2[0], $status)]['status']);
    }

    public function test_rollback_of_two_steps_returns_to_an_empty_schema(): void
    {
        $this->ship(self::RELEASE_1);
        $this->engine()->run();
        $this->ship(self::RELEASE_2);
        $this->engine()->run();

        $result = $this->engine()->rollback(steps: 2);

        self::assertSame(3, $result->rolledBackCount());
        foreach (['patients', 'visits', 'appointments'] as $table) {
            self::assertFalse($this->driver->tableExists($table), $table);
        }
    }

    /** Copy a release's files from this example into the app's migrations folder. */
    private function ship(array $files): void
    {
        foreach ($files as $file) {
            copy(dirname(__DIR__) . '/migrations/' . $file, $this->dir . '/' . $file);
        }
    }

    /**
     * A fresh engine over the SAME database, as a new deploy would build one —
     * which is what proves the batch history lives in the database, not in the
     * engine object.
     */
    private function engine(): LetMigrate
    {
        return LetMigrate::fromRegistry(
            DriverRegistry::fromDriverAndGrammar('sqlite', $this->driver, new SQLiteGrammar()),
            ['paths' => [$this->dir]],
        );
    }

    /** @return list<string> */
    private function columns(string $table): array
    {
        $columns = $this->driver->listColumns($table);
        sort($columns);

        return $columns;
    }

    /** status() is keyed by migration name; find the key for a file either way it is spelled. */
    private function key(string $file, array $status): string
    {
        foreach (array_keys($status) as $key) {
            if ($key === $file || $key . '.php' === $file) {
                return $key;
            }
        }

        self::fail("{$file} is not in status(): " . implode(', ', array_keys($status)));
    }
}
