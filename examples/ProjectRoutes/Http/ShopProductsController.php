<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Http;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use Examples\ProjectRoutes\Products\ProductsContract;

/**
 * The project's own version of the module's GET /products page. Declaring the
 * same METHOD + path replaces the module's route; the module stays untouched.
 */
final class ShopProductsController
{
    public function __construct(private readonly ProductsContract $products) {}

    public function index(Request $request): Response
    {
        $names = array_column($this->products->all(), 'name');

        return Response::json(['source' => 'project', 'names' => $names]);
    }
}
