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

        // The worker builds a job from the container only when it is BOUND
        // there (otherwise it calls `new Job()` with no arguments), so a job
        // with constructor dependencies is bound explicitly.
        $container->bind(BuildReport::class, static fn($c) => new BuildReport($c->make(ReportStore::class)));
        $container->bind(FlakyExport::class, static fn($c) => new FlakyExport($c->make(ReportStore::class)));
    }

    /**
     * module.json jobs[] declares each job's queue and retry; this maps the job
     * NAME to its handler class, which is what the worker resolves by.
     */
    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        $worker->job('reports.build', BuildReport::class);
        $worker->job('reports.flaky', FlakyExport::class);
    }
}
