<?php

declare(strict_types=1);

/** The application: one module whose routes are documented by GET /openapi.json. */

use Examples\OpenApiSpec\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
