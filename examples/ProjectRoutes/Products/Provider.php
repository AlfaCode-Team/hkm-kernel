<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Products;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

final class Provider implements ModuleContract
{
    /**
     * How many times register() ran. Only here so the test can SEE on-demand
     * loading: a request that does not need this module never calls it.
     */
    public static int $registrations = 0;

    public function solves(): string { return 'example.products'; }

    public function requires(): array { return []; }

    public function exposes(): array { return [ProductsContract::class]; }

    public function register(ModuleContainer $container): void
    {
        self::$registrations++;

        $container->bind(ProductsContract::class, static fn() => new ProductList());
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
