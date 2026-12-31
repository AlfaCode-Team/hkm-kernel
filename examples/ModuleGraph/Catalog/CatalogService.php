<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Catalog;

/** The implementation behind the contract; it may use catalog internals freely. */
final class CatalogService implements ProductCatalog
{
    public function __construct(private readonly PriceBook $prices) {}

    public function priceOf(string $sku): ?int
    {
        return $this->prices->all()[$sku] ?? null;
    }
}
