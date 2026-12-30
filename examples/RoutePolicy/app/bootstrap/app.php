<?php

declare(strict_types=1);

/**
 * The application: two "installed plugins" (mail, reports) and a project
 * route. The project hides the mail plugin's demo pages with a prefix
 * policy, without touching the plugin. To try the allow-list instead, swap
 * the configure line for:
 *
 *   $b->withRouteAllowPolicy(['GET /mail/status', 'example.reports'])
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Kernel;
use Examples\RoutePolicy\Http\HealthController;
use Examples\RoutePolicy\Mail\Provider as MailProvider;
use Examples\RoutePolicy\Reports\Provider as ReportsProvider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:      dirname(__DIR__, 2),
    modules:   [MailProvider::class, ReportsProvider::class],
    routes:    [['method' => 'GET', 'path' => '/health', 'handler' => HealthController::class . '@health']],
    configure: static fn (Kernel $b): Kernel => $b->withRoutePolicy(['GET /mail/demo/*']),
);
