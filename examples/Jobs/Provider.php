<?php

declare(strict_types=1);

namespace Examples\Jobs;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.jobs'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    /** Runs for an HTTP request AND for every job the worker takes from this module. */
    public function register(ModuleContainer $container): void
    {
        $container->bind(ReportStore::class, static fn($c) => new ReportStore($c->make(DatabasePort::class)));

        // The jobs need no binding: the worker builds them through this
        // container, which autowires their ReportStore like a controller's.
    }

    /**
     * Nothing to map: module.json jobs[] declares each job's handler, queue and
     * retry, and the worker resolves a job NAME through that. `$worker->job()`
     * is still there for a job that module.json does not declare.
     */
    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
    }
}
