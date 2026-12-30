<?php

declare(strict_types=1);

/**
 * The working graph: Catalog serves Orders; Reports stands alone.
 * (The broken modules under Broken/ are test-only: they would stop this boot.)
 */

use Examples\ModuleGraph\Catalog\Provider as Catalog;
use Examples\ModuleGraph\Orders\Provider as Orders;
use Examples\ModuleGraph\Reports\Provider as Reports;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Catalog::class, Orders::class, Reports::class],
);
