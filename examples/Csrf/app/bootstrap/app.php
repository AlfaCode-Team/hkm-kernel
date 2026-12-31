<?php

declare(strict_types=1);

/**
 * The application: the forms module behind CsrfTokenLayer. Returns the built
 * Kernel; app/public/index.php serves it.
 *
 * The layer signs and verifies with APP_KEY, which it reads in its constructor
 * (index.php sets the examples' dev APP_KEY before this file runs). GET
 * /forms/token hands a page its token.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Layers\CsrfTokenLayer;
use Examples\Csrf\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:     dirname(__DIR__, 2),
    modules:  [Provider::class],
    security: [new CsrfTokenLayer(exemptPaths: ['/forms/webhooks'])],
);
