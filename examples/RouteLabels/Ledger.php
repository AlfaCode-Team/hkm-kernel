<?php

declare(strict_types=1);

namespace Examples\RouteLabels;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * Where this example's three sinks write, so a request (or a test) can read
 * back what the labels recorded. Kept in the CachePort, not in a static: it has
 * to survive between requests when the example is served.
 */
final class Ledger
{
    public function __construct(private readonly CachePort $cache) {}

    /** @param array<string, mixed> $entry */
    public function append(string $list, array $entry): void
    {
        $items   = (array) ($this->cache->get('ledger.' . $list) ?? []);
        $items[] = $entry;
        $this->cache->set('ledger.' . $list, $items);
    }

    public function count(string $metric, int $by): void
    {
        $counts          = (array) ($this->cache->get('ledger.usage') ?? []);
        $counts[$metric] = ($counts[$metric] ?? 0) + $by;
        $this->cache->set('ledger.usage', $counts);
    }

    /** @return array{audit: list<mixed>, usage: array<string, int>, events: list<mixed>} */
    public function all(): array
    {
        return [
            'audit'  => (array) ($this->cache->get('ledger.audit') ?? []),
            'usage'  => (array) ($this->cache->get('ledger.usage') ?? []),
            'events' => (array) ($this->cache->get('ledger.events') ?? []),
        ];
    }
}
