<?php

declare(strict_types=1);

/**
 * The application, with metrics and tracing bound. Metrics go to
 * var/metrics.jsonl (read back by GET /metrics); spans are kept per request.
 * In production these two lines are a Prometheus/OTel adapter instead —
 * no module changes.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{MetricsPort, TracerPort};
use Examples\Observability\{FileMetrics, MemoryTracer, Provider};
use Examples\Support\ExampleApp;

$root = dirname(__DIR__, 2);

return ExampleApp::build(
    root:    $root,
    modules: [Provider::class],
    ports:   [
        MetricsPort::class => new FileMetrics($root . '/var/metrics.jsonl'),
        TracerPort::class  => new MemoryTracer(),
    ],
);
