<?php

declare(strict_types=1);

/**
 * The application: one module that runs this folder's migrations/ against the
 * example's SQLite file, var/app.sqlite.
 */

use Examples\Migrations\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
