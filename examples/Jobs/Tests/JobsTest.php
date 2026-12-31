<?php

declare(strict_types=1);

namespace Examples\Jobs\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{DatabasePort, QueuePort};
use Examples\Jobs\Provider;
use Examples\Support\ExampleTestCase;
use Project\Infrastructure\PdoDatabase;

/**
 * HTTP queues the work; `$kernel->workerLoop()->run()` does it. Every run is
 * bounded by maxIterations equal to the jobs expected, so the loop never idles
 * and nothing depends on signals or timeouts (which Windows does not have).
 */
final class JobsTest extends ExampleTestCase
{
    private PdoDatabase $sqlite;
    private SigningQueue $jobs;

    protected function setUp(): void
    {
        if (!extension_loaded('pdo_sqlite')) {
            self::markTestSkipped('pdo_sqlite is not installed.');
        }

        parent::setUp();
        $this->sqlite = new PdoDatabase('sqlite::memory:');
    }

    private function start(string $secret = ''): void
    {
        $this->jobs = new SigningQueue($secret);

        $builder = $this->builder()
            ->withModules([Provider::class])
            ->withPorts([DatabasePort::class => $this->sqlite, QueuePort::class => $this->jobs]);

        if ($secret !== '') {
            $builder->withWorkerSecret($secret);
        }

        $this->use($builder);
    }

    public function test_a_request_queues_the_job_and_the_worker_runs_it(): void
    {
        $this->start();

        $this->postJson('/reports', ['name' => 'january'])->assertStatus(202);
        self::assertSame(1, $this->jobs->size('reports'), 'queued, not run, by the request');

        $this->kernel->workerLoop()->run(maxIterations: 1, queue: 'reports');

        self::assertSame(['reports.build'], $this->jobs->acked);
        $this->get('/reports')->assertOk()->assertJsonFragment([
            'queued'  => 0,
            'reports' => [['name' => 'january', 'status' => 'built', 'detail' => '']],
        ]);
    }

    /**
     * reports.flaky declares {"strategy": "linear", "base": 30}: linear waits
     * 30 × N seconds after failure N — 30s before the 2nd run, 60s before the 3rd.
     */
    public function test_a_throwing_job_is_released_with_its_declared_backoff(): void
    {
        $this->start();
        $this->post('/reports/flaky')->assertStatus(202);

        $this->kernel->workerLoop()->run(maxIterations: 2, queue: 'reports');

        self::assertSame([
            ['job' => 'reports.flaky', 'delay' => 30, 'attempts' => 1],
            ['job' => 'reports.flaky', 'delay' => 60, 'attempts' => 2],
        ], $this->jobs->released);
        self::assertSame([], $this->jobs->deadLetters);
    }

    public function test_a_job_out_of_attempts_runs_failed_and_is_dead_lettered(): void
    {
        $this->start();
        $this->post('/reports/flaky');

        // Runs 1 and 2 are released; run 3 is the last of retry.max 3.
        $this->kernel->workerLoop()->run(maxIterations: 3, queue: 'reports');

        self::assertCount(2, $this->jobs->released);
        self::assertSame(0, $this->jobs->size('reports'), 'it is not retried again');
        self::assertSame([], $this->jobs->acked, 'an exhausted job is not deleted');
        self::assertSame(
            [['job' => 'reports.flaky', 'reason' => 'export target unreachable']],
            $this->jobs->deadLetters,
            'it lands in the dead-letter store, with the job\'s own error as the reason',
        );

        // failed() recorded it where people look.
        $this->get('/reports')->assertJsonFragment([
            'reports' => [['name' => 'export', 'status' => 'failed', 'detail' => 'export target unreachable']],
        ]);
    }

    public function test_with_a_worker_secret_a_signed_job_runs(): void
    {
        $this->start(secret: 'worker-secret-for-the-example');
        $this->postJson('/reports', ['name' => 'signed']);

        $this->kernel->workerLoop()->run(maxIterations: 1, queue: 'reports');

        self::assertSame(['reports.build'], $this->jobs->acked);
        self::assertSame([], $this->jobs->deadLetters);
    }

    /** Edited in transit: the signature no longer verifies, so it never runs. */
    public function test_a_tampered_job_is_refused_and_dead_lettered(): void
    {
        $this->start(secret: 'worker-secret-for-the-example');
        $this->postJson('/reports', ['name' => 'honest']);
        $this->jobs->tamper('reports', ['name' => 'forged']);

        $this->kernel->workerLoop()->run(maxIterations: 1, queue: 'reports');

        self::assertSame([], $this->jobs->acked);
        self::assertCount(1, $this->jobs->deadLetters);
        self::assertStringContainsString('signature does not verify', $this->jobs->deadLetters[0]['reason']);
        $this->get('/reports')->assertJsonFragment(['reports' => []]);
    }

    /** No secret on the producer, a secret on the worker: unsigned is refused too. */
    public function test_an_unsigned_job_is_refused_when_the_worker_has_a_secret(): void
    {
        $this->start(secret: 'worker-secret-for-the-example');
        $this->jobs->ready['reports'][] = [
            'id' => 'x', 'job' => 'reports.build', 'data' => ['name' => 'x'], 'queue' => 'reports',
            'attempts' => 0, 'signature' => '',
        ];

        $this->kernel->workerLoop()->run(maxIterations: 1, queue: 'reports');

        self::assertStringContainsString('unsigned', $this->jobs->deadLetters[0]['reason']);
    }
}
