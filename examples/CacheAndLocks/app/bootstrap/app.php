<?php

declare(strict_types=1);

/**
 * The application. CachePort is FileCache under var/cache (ExampleApp's
 * default), so counters, cached reports and locks survive between requests.
 * Swap in InMemoryCache or a Redis adapter here and CacheController does not
 * change — that is the point of the port.
 */

use Examples\CacheAndLocks\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
