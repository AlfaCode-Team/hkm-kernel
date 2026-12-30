<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Inventory;

/** An in-memory stand-in for a real stock table. */
final class Stock implements StockContract
{
    private const LEVELS = ['apple' => 12, 'pear' => 0];

    public function count(string $sku): int
    {
        return self::LEVELS[$sku] ?? 0;
    }
}
