<?php

declare(strict_types=1);

/** The application: routes that show Collection, Arr, Str and Entity at work. */

use Examples\SupportHelpers\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
