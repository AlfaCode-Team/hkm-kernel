<?php

declare(strict_types=1);

/**
 * The application. The circuit breaker keeps its state in the CachePort
 * (FileCache under var/cache), so a circuit tripped by one request is still
 * open for the next — which is what makes a breaker useful under PHP-FPM.
 */

use Examples\PoolsAndBreaker\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
