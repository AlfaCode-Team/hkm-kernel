<?php

declare(strict_types=1);

namespace Examples\Container\Discounts;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.container.discounts'; }

    public function requires(): array { return []; }

    public function exposes(): array { return [DiscountPolicy::class]; }

    public function register(ModuleContainer $container): void
    {
        $container->bind(DiscountPolicy::class, static fn() => new TenPercentOff());
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
