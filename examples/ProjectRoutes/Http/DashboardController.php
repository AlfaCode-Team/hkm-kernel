<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Http;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use Examples\ProjectRoutes\Products\ProductsContract;

/**
 * A project page that uses the products module through its CONTRACT. Its
 * route must say `requires: ["example.products"]`, or there is nothing to
 * inject: project routes load no module unless they ask.
 */
final class DashboardController
{
    public function __construct(private readonly ProductsContract $products) {}

    public function index(Request $request): Response
    {
        return Response::json(['productCount' => count($this->products->all())]);
    }
}
