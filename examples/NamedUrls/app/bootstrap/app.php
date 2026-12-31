<?php

declare(strict_types=1);

/**
 * The application: the invites module. UrlGenerator takes its base from
 * APP_URL (for absolute links) and signs with APP_KEY; ExampleApp sets a
 * development APP_KEY, and APP_URL defaults to the php -S address below.
 */

use Examples\NamedUrls\Provider;
use Examples\Support\ExampleApp;

$current = $_ENV['APP_URL'] ?? $_SERVER['APP_URL'] ?? getenv('APP_URL');
if ($current === false || $current === '') {
    $_ENV['APP_URL'] = $_SERVER['APP_URL'] = 'http://127.0.0.1:8000';
}

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
