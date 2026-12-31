<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes;

use Examples\ProjectRoutes\Http\{DashboardController, PingController, ShopProductsController};

/** The project's routes: the same shape as the "routes" list of a proj.json. */
final class Routes
{
    /** @return list<array<string, mixed>> for Kernel::withRoutes() */
    public static function all(): array
    {
        return [
            // Needs nothing: no module's register() runs for it.
            ['method' => 'GET', 'path' => '/ping', 'handler' => PingController::class . '@ping'],

            // Opts ONE module in, for this route only.
            [
                'method'   => 'GET',
                'path'     => '/dashboard',
                'handler'  => DashboardController::class . '@index',
                'requires' => ['example.products'],
            ],

            // Same METHOD + path as the module's route: the project's wins.
            [
                'method'   => 'GET',
                'path'     => '/products',
                'handler'  => ShopProductsController::class . '@index',
                'requires' => ['example.products'],
            ],
        ];
    }
}
