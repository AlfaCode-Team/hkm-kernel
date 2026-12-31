<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Orders;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use Examples\ModuleGraph\Catalog\PriceBook;
use Examples\ModuleGraph\Catalog\ProductCatalog;
use Examples\ModuleGraph\LoadLog;

final class OrdersController
{
    /** Autowired from Catalog's PUBLIC binding — allowed because orders requires example.catalog. */
    public function __construct(private readonly ProductCatalog $catalog) {}

    public function quote(Request $request, string $sku): Response
    {
        $price = $this->catalog->priceOf($sku);

        return $price === null
            ? Response::notFound()
            // "loaded": which register() calls ran for THIS request (see LoadLog).
            : Response::json(['sku' => $sku, 'quantity' => 3, 'total' => $price * 3, 'loaded' => LoadLog::$registered]);
    }

    /**
     * Reaches past the contract for Catalog's INTERNAL PriceBook, from the
     * orders scope. The container refuses (ScopeViolationException) and the
     * error stage turns that into a 500 — nothing leaks.
     */
    public function peek(Request $request): Response
    {
        $prices = $request->container()?->makeInScope(PriceBook::class, 'example.orders');

        return Response::json(['leaked' => $prices instanceof PriceBook ? $prices->all() : null]);
    }
}
