<?php

declare(strict_types=1);

namespace Examples\FileQueue;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

/**
 * module.json declares the jobs (name, handler, retry) and the worker resolves
 * a job NAME through it, so this class only binds what the jobs need.
 */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.receipts'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    /** Runs in each job's own scoped container, exactly as it does per request. */
    public function register(ModuleContainer $container): void
    {
        // The jobs are autowired from this container: their constructors get
        // the Outbox without being bound themselves.
        $container->bind(Outbox::class);
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        // Nothing to map. Producers push the NAME and module.json names its
        // handler, so the class can be renamed without stranding jobs already
        // sitting in the queue.
    }
}
