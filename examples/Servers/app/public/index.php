<?php

declare(strict_types=1);

// Front controller: every request comes in here (php -S ... index.php, or hkm run).
require dirname(__DIR__, 4) . '/vendor/autoload.php';

// Dev defaults (APP_KEY, BOOT_CACHE) first: app.php builds layers that read them.
\Examples\Support\ExampleApp::environment();

\Examples\Support\ExampleApp::serve(require dirname(__DIR__) . '/bootstrap/app.php');
