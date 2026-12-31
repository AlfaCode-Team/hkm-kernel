<?php

declare(strict_types=1);

namespace Examples\CliCommands;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * The commands' shared service, kept in the CachePort so the count survives
 * between separate `php app/console.php …` runs (FileCache in var/cache/).
 */
final class StockLedger
{
    public function __construct(private readonly CachePort $cache) {}

    public function add(string $sku, int $quantity): int
    {
        $total = ($this->count($sku) ?? 0) + $quantity;
        $this->cache->set('example.stock.' . $sku, $total);

        return $total;
    }

    public function count(string $sku): ?int
    {
        $value = $this->cache->get('example.stock.' . $sku);

        return $value === null ? null : (int) $value;
    }
}
