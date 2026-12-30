<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Products;

final class ProductList implements ProductsContract
{
    public function all(): array
    {
        return [['id' => 1, 'name' => 'Kettle'], ['id' => 2, 'name' => 'Toaster']];
    }
}
