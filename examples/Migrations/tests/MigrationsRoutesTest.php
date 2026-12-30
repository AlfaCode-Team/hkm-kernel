<?php

declare(strict_types=1);

namespace Examples\Migrations\Tests;

use Examples\Migrations\Provider;
use Examples\Support\ExampleTestCase;

/**
 * The served app's routes, through a real kernel. The database is the test
 * root's var/app.sqlite — the same place the served example keeps it.
 */
final class MigrationsRoutesTest extends ExampleTestCase
{
    protected function setUp(): void
    {
        if (!extension_loaded('pdo_sqlite')) {
            self::markTestSkipped('pdo_sqlite is not installed.');
        }

        parent::setUp();
    }

    protected function tearDown(): void
    {
        // Windows cannot delete a file a PDO handle still holds: drop the kernel
        // (and with it every SQLite connection) before the root is removed.
        $this->kernel = null;
        gc_collect_cycles();

        parent::tearDown();
    }

    public function test_run_status_and_rollback_over_http(): void
    {
        $this->boot(modules: [Provider::class]);

        self::assertSame(
            ['pending', 'pending', 'pending'],
            array_column($this->get('/migrations')->assertOk()->json()['migrations'], 'status'),
        );

        $this->post('/migrations/run')
            ->assertOk()
            ->assertJsonFragment(['batch' => 1, 'tables' => ['appointments', 'patients', 'visits']]);

        $this->post('/migrations/rollback')->assertOk()->assertJsonFragment(['tables' => []]);
    }
}
