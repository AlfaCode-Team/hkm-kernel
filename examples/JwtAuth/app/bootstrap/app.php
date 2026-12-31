<?php

declare(strict_types=1);

/**
 * The application: the account module behind JwtLayer. Returns the built
 * Kernel; app/public/index.php serves it.
 */

use Examples\JwtAuth\{DemoTokenController, JwtLayer, Provider};
use Examples\Support\ExampleApp;

// A dev-only signing key, used only when the environment sets none. HS256 keys
// must be at least 32 bytes. A real project sets JWT_SECRET in .env.
if ((string) env('JWT_SECRET', '') === '') {
    $_ENV['JWT_SECRET'] = $_SERVER['JWT_SECRET'] = 'examples-only-jwt-secret-never-use-in-production';
}

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
    routes:  [
        // DEMO ONLY: mints a token for anyone. Remove in a real project.
        ['method' => 'GET', 'path' => '/dev/token', 'handler' => DemoTokenController::class . '@issue'],
    ],
    security: [
        new JwtLayer((string) env('JWT_SECRET'), publicPrefixes: ['/account/status', '/dev/token']),
    ],
);
