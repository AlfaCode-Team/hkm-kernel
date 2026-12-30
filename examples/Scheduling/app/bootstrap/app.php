<?php

declare(strict_types=1);

/**
 * The application: one module whose module.json declares a schedule. Default
 * ports: FileQueue (where the job task lands) and FileCache (which holds the
 * overlap lock), both under var/.
 */

use Examples\Scheduling\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
