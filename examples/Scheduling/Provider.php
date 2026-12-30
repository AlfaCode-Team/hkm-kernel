<?php

declare(strict_types=1);

namespace Examples\Scheduling;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

/**
 * Nothing to bind: the schedule is declared in module.json and the Scheduler is
 * a kernel service. boot() only registers the command the schedule runs.
 */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.scheduling'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void {}

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        // A class-string: the CLI builds it through the core container, which
        // injects the CachePort.
        $cli->command(PruneSessionsCommand::class);
    }
}
