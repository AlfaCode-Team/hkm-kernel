<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Broken\DuplicateCatalog;

use Examples\ModuleGraph\Broken\InertModule;

/** Claims the domain Catalog already solves. */
final class Provider extends InertModule
{
    public function solves(): string { return 'example.catalog'; }
}
