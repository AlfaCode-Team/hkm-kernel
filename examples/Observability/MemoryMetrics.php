<?php

declare(strict_types=1);

namespace Examples\Observability;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\MetricsPort;

/**
 * A MetricsPort that keeps everything in an array. In production you bind a
 * Prometheus/StatsD/OTel adapter in its place; the kernel does not change.
 */
final class MemoryMetrics implements MetricsPort
{
    /** @var list<array{type: string, name: string, value: int|float, labels: array<string, string>}> */
    public array $recorded = [];

    public function counter(string $name, int|float $by = 1, array $labels = []): void
    {
        $this->recorded[] = ['type' => 'counter', 'name' => $name, 'value' => $by, 'labels' => $labels];
    }

    public function gauge(string $name, int|float $value, array $labels = []): void
    {
        $this->recorded[] = ['type' => 'gauge', 'name' => $name, 'value' => $value, 'labels' => $labels];
    }

    public function histogram(string $name, int|float $value, array $labels = []): void
    {
        $this->recorded[] = ['type' => 'histogram', 'name' => $name, 'value' => $value, 'labels' => $labels];
    }

    public function timing(string $name, float $milliseconds, array $labels = []): void
    {
        $this->recorded[] = ['type' => 'timing', 'name' => $name, 'value' => $milliseconds, 'labels' => $labels];
    }

    /** @return list<array<string, string>> the label sets emitted under $name */
    public function labels(string $name): array
    {
        return array_values(array_map(
            static fn(array $m): array => $m['labels'],
            array_filter($this->recorded, static fn(array $m): bool => $m['name'] === $name),
        ));
    }
}
