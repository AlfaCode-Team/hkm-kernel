<?php

declare(strict_types=1);

/**
 * The application. The same kernel serves HTTP (app/public/index.php) and
 * runs the declared server (app/server/run.php); both share the FileCache
 * under var/cache, so GET /heartbeat sees what the server process writes.
 */

use Examples\Servers\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
