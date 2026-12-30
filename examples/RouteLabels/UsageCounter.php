<?php

declare(strict_types=1);

namespace Examples\RouteLabels;

/**
 * The sink for "metric" labels. The kernel names no class: any object on the
 * request's `usage` attribute that has count(string $metric, int $by) will do.
 */
final class UsageCounter
{
    public function __construct(private readonly Ledger $ledger) {}

    public function count(string $metric, int $by = 1): void
    {
        $this->ledger->count($metric, $by);
    }
}
