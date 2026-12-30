<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Inventory;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

/**
 * A module with no routes of its own: it only publishes StockContract. Project
 * routes reach it by naming its domain in `requires`.
 */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.inventory'; }

    public function requires(): array { return []; }

    public function exposes(): array { return [StockContract::class]; }

    public function register(ModuleContainer $container): void
    {
        $container->bind(StockContract::class, static fn() => new Stock());
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
