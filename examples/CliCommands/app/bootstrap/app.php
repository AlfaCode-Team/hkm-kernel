<?php

declare(strict_types=1);

/**
 * The application: one module that contributes CLI commands. Shared by the web
 * front controller (app/public/index.php) and the console (app/console.php).
 */

use Examples\CliCommands\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
