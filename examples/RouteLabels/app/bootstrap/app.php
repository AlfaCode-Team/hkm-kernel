<?php

declare(strict_types=1);

/**
 * The invoices module with its three sinks. They write to the file cache under
 * var/cache/, and GET /invoices/ledger reads back what they recorded.
 */

use Examples\RouteLabels\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
