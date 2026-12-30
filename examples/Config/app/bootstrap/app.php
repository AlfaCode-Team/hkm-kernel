<?php

declare(strict_types=1);

/**
 * The application.
 *
 * The billing module declares BILLING_API_KEY as required in its module.json,
 * so the kernel refuses to boot without it. Values come from the real
 * environment first, then .env, then .env.example — so the example runs as
 * cloned, and `cp .env.example .env` is how you change them. (A real project
 * ships no working secrets in .env.example.)
 */

use Examples\Config\Billing\Provider;
use Examples\Support\ExampleApp;

$root = dirname(__DIR__, 2);

foreach ([$root . '/.env', $root . '/.env.example'] as $file) {
    if (!is_file($file)) {
        continue;
    }
    foreach (file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: [] as $line) {
        if (str_starts_with(ltrim($line), '#') || !str_contains($line, '=')) {
            continue;
        }
        [$key, $value] = array_map('trim', explode('=', $line, 2));
        // Never overwrite: the real environment wins, and .env wins over .env.example.
        if (!isset($_ENV[$key]) && !isset($_SERVER[$key]) && getenv($key) === false) {
            $_ENV[$key] = $_SERVER[$key] = $value;
        }
    }
}

return ExampleApp::build(
    root:    $root,
    modules: [Provider::class],
);
