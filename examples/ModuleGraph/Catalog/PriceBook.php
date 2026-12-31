<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Catalog;

/**
 * Catalog's INTERNAL data source. Bound with bindInternal(), so only code
 * running in the catalog scope can resolve it — swapping it for a database
 * later can never break another module.
 */
final class PriceBook
{
    /** @return array<string, int> */
    public function all(): array
    {
        return ['pen' => 150, 'notebook' => 420];
    }
}
