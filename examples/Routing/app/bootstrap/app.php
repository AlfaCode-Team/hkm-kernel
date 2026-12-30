<?php

declare(strict_types=1);

/**
 * The application: the catalog module, served with the two opt-in routing
 * behaviours switched ON so you can see them (both are off by default):
 *
 *   ROUTE_METHOD_NOT_ALLOWED=true  a wrong method is a 405 + Allow, not a 404
 *   ROUTE_TRAILING_SLASH=redirect  /catalog/ is sent (301) to /catalog
 *
 * Set either in the environment to try the other values (false; strict|ignore).
 */

use Examples\Routing\Provider;
use Examples\Support\ExampleApp;

foreach (['ROUTE_METHOD_NOT_ALLOWED' => 'true', 'ROUTE_TRAILING_SLASH' => 'redirect'] as $key => $value) {
    $current = $_ENV[$key] ?? $_SERVER[$key] ?? getenv($key);
    if ($current === false || $current === '') {
        $_ENV[$key] = $_SERVER[$key] = $value;
    }
}

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
