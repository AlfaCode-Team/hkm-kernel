<?php

declare(strict_types=1);

/**
 * The application: which modules, which ports, which security layers.
 * Returns the built Kernel. app/public/index.php serves it.
 */

use Examples\HelloModule\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
