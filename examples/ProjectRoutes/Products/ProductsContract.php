<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Products;

/** The module's published contract: the only thing project code may depend on. */
interface ProductsContract
{
    /** @return list<array{id: int, name: string}> */
    public function all(): array;
}
