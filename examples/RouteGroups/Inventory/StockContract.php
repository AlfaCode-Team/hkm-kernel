<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Inventory;

/** What the inventory module publishes. Project code depends on this, never on Stock. */
interface StockContract
{
    public function count(string $sku): int;
}
