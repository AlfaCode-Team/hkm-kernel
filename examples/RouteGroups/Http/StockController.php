<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Http;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use Examples\RouteGroups\Inventory\StockContract;

/**
 * Needs the inventory module's contract. It gets one only because its routes
 * sit in a group that `requires` example.inventory.
 */
final class StockController
{
    public function __construct(private readonly StockContract $stock) {}

    public function show(Request $request, string $sku): Response
    {
        return Response::json(['sku' => $sku, 'count' => $this->stock->count($sku)]);
    }

    public function inStock(Request $request, string $sku): Response
    {
        return Response::json(['sku' => $sku, 'inStock' => $this->stock->count($sku) > 0]);
    }
}
