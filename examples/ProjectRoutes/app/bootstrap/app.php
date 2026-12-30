<?php

declare(strict_types=1);

/**
 * The application: the products module plus the project's own routes
 * (Routes.php): one needing no module, one requiring the products module,
 * and one replacing the module's GET /products page.
 */

use Examples\ProjectRoutes\Products\Provider as ProductsProvider;
use Examples\ProjectRoutes\Routes;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [ProductsProvider::class],
    routes:  Routes::all(),
);
