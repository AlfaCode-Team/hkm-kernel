<?php

declare(strict_types=1);

namespace Examples\Container\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.container.shop'; }

    /** Deliberately NOT requiring discounts: only one route opts into it. */
    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    /** Runs on a FRESH ModuleContainer for every request. */
    public function register(ModuleContainer $container): void
    {
        $container->singleton(RequestTally::class, static fn() => new RequestTally());
        $container->bind(Cart::class, static fn($c) => new Cart($c->make(RequestTally::class)));
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
