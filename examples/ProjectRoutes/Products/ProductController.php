<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Products;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** The module's own pages, as the plugin author wrote them. */
final class ProductController
{
    public function __construct(private readonly ProductsContract $products) {}

    public function index(Request $request): Response
    {
        return Response::json(['source' => 'module', 'products' => $this->products->all()]);
    }

    public function show(Request $request, string $id): Response
    {
        return Response::json(['source' => 'module', 'id' => (int) $id]);
    }
}
