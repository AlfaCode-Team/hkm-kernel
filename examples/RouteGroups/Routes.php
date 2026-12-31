<?php

declare(strict_types=1);

namespace Examples\RouteGroups;

use Examples\RouteGroups\Http\{SiteController, StockController};

/**
 * The project's route groups: the same shape as the "groups" block of a
 * proj.json. A group says ONCE what every route inside it shares, and the
 * whole tree is flattened into ordinary routes at boot, so it costs nothing
 * per request.
 */
final class Routes
{
    /** @return array<string, mixed> for Kernel::withRouteGroups() */
    public static function groups(): array
    {
        $site  = SiteController::class;
        $stock = StockController::class;

        return [
            'groups' => [
                // Nesting: prefixes and names concatenate outer-to-inner,
                // filters are merged in the same order.
                [
                    'prefix'  => '/api',
                    'name'    => 'api.',
                    'filters' => ['audit'],
                    'groups'  => [[
                        'prefix'  => '/v1',
                        'name'    => 'v1.',
                        'filters' => ['staff'],
                        'routes'  => [
                            ['method' => 'GET', 'path' => '/ping', 'handler' => "{$site}@ping", 'name' => 'ping'],
                        ],
                    ]],
                ],

                // `requires` on the group: every route inside gets the
                // inventory module's contract, without repeating it per route.
                [
                    'prefix'   => '/stock',
                    'name'     => 'stock.',
                    'requires' => ['example.inventory'],
                    'routes'   => [
                        ['method' => 'GET', 'path' => '/{sku:alpha}',          'handler' => "{$stock}@show",    'name' => 'show'],
                        ['method' => 'GET', 'path' => '/{sku:alpha}/in-stock', 'handler' => "{$stock}@inStock", 'name' => 'in-stock'],
                    ],
                ],

                // Host-based groups. All three declare the same `GET /`: the
                // domain is part of the route key, so they do not collide.
                ['domain'    => 'shop.example.test', 'routes' => [['method' => 'GET', 'path' => '/', 'handler' => "{$site}@exact"]]],
                ['domain'    => '*.example.test',    'routes' => [['method' => 'GET', 'path' => '/', 'handler' => "{$site}@wildcard"]]],
                ['subdomain' => 'shop',              'routes' => [['method' => 'GET', 'path' => '/', 'handler' => "{$site}@subdomain"]]],
            ],

            // Ungrouped project routes sit beside the groups and answer on every host.
            'routes' => [
                ['method' => 'GET', 'path' => '/', 'handler' => "{$site}@shared"],
            ],
        ];
    }
}
