<?php

declare(strict_types=1);

/**
 * The application: previews the sidecar daemon this module declares. Nothing
 * is downloaded or installed by serving it.
 */

use Examples\Daemons\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
