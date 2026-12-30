<?php

declare(strict_types=1);

/**
 * The application: no routes of its own in modules, only project route
 * groups (Routes.php). The inventory module serves the group that requires
 * it; the audit module provides the `audit` and `staff` filter aliases.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Kernel;
use Examples\RouteGroups\Audit\Provider as AuditProvider;
use Examples\RouteGroups\Inventory\Provider as InventoryProvider;
use Examples\RouteGroups\Routes;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:      dirname(__DIR__, 2),
    modules:   [InventoryProvider::class, AuditProvider::class],
    configure: static fn (Kernel $b): Kernel => $b->withRouteGroups(Routes::groups()),
);
