<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Orders;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use Examples\ModuleGraph\LoadLog;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.orders'; }

    /** Mirrors module.json "requires" — the manifest is what the kernel reads. */
    public function requires(): array { return ['example.catalog']; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void
    {
        LoadLog::$registered[] = $this->solves();
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
