<?php

declare(strict_types=1);

namespace Examples\Observability\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{MetricsPort, TracerPort};
use Examples\Observability\{FileMetrics, MemoryTracer, Provider};
use Examples\Support\ExampleTestCase;

/** The served setup: metrics written to var/, read back by GET /metrics. */
final class FileMetricsTest extends ExampleTestCase
{
    public function test_metrics_survive_in_a_file_and_are_served(): void
    {
        $this->boot(modules: [Provider::class], ports: [
            MetricsPort::class => new FileMetrics($this->path('var/metrics.jsonl')),
            TracerPort::class  => new MemoryTracer(),
        ]);

        $this->get('/orders/1')->assertOk();
        $this->get('/orders/2')->assertOk();
        $this->get('/nowhere')->assertNotFound();

        $counts = $this->get('/metrics')->assertOk()->json()['requests'];

        self::assertSame(2, $counts['GET /orders/{id:num} 200']);
        self::assertSame(1, $counts['unmatched 404']);
    }
}
