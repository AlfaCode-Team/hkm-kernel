<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Catalog;

/**
 * Catalog's PUBLISHED contract. It is the only thing another module may depend
 * on: Orders type-hints this interface, never CatalogService or PriceBook.
 */
interface ProductCatalog
{
    /** Price in cents, or null when the SKU is unknown. */
    public function priceOf(string $sku): ?int;
}
