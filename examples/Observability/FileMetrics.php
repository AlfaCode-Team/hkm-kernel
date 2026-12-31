<?php

declare(strict_types=1);

namespace Examples\Observability;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\MetricsPort;

/**
 * A MetricsPort that appends one JSON line per sample to a file, so the
 * numbers survive between requests when the example is served (each request
 * is a fresh PHP process). A real deployment binds a Prometheus/StatsD/OTel
 * adapter here instead; nothing else changes.
 */
final class FileMetrics implements MetricsPort
{
    public function __construct(private readonly string $file) {}

    public function counter(string $name, int|float $by = 1, array $labels = []): void
    {
        $this->write('counter', $name, $by, $labels);
    }

    public function gauge(string $name, int|float $value, array $labels = []): void
    {
        $this->write('gauge', $name, $value, $labels);
    }

    public function histogram(string $name, int|float $value, array $labels = []): void
    {
        $this->write('histogram', $name, $value, $labels);
    }

    public function timing(string $name, float $milliseconds, array $labels = []): void
    {
        $this->write('timing', $name, $milliseconds, $labels);
    }

    /**
     * Request counts per "METHOD route status" — one line per time series,
     * which is what a metrics backend would store.
     *
     * @return array<string, int>
     */
    public function requestCounts(): array
    {
        $counts = [];
        $lines  = is_file($this->file) ? (file($this->file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: []) : [];

        foreach ($lines as $line) {
            $sample = json_decode($line, true);
            if (!is_array($sample) || ($sample['name'] ?? '') !== 'http.server.requests') {
                continue;
            }
            $series = $sample['labels']['route'] . ' ' . $sample['labels']['status'];
            $counts[$series] = ($counts[$series] ?? 0) + (int) $sample['value'];
        }
        ksort($counts);

        return $counts;
    }

    /** @param array<string, string> $labels */
    private function write(string $type, string $name, int|float $value, array $labels): void
    {
        $dir = dirname($this->file);
        if (!is_dir($dir)) {
            mkdir($dir, 0775, true);
        }

        file_put_contents(
            $this->file,
            json_encode(['type' => $type, 'name' => $name, 'value' => $value, 'labels' => $labels], JSON_UNESCAPED_SLASHES) . "\n",
            FILE_APPEND | LOCK_EX,
        );
    }
}
