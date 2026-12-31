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
 * module.json declares the jobs (name, handler, retry); this class binds what
 * they need and maps each job NAME to its class for the worker.
 */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.receipts'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    /** Runs in each job's own scoped container, exactly as it does per request. */
    public function register(ModuleContainer $container): void
    {
        $container->bind(Outbox::class);
        // WorkerLoop autowires a job only when it is BOUND (its constructor gets
        // the Outbox); an unbound job class is built with a bare `new`.
        $container->bind(SendReceiptJob::class);
        $container->bind(FlakyJob::class);
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        // Producers push the NAME, so the class can be renamed without
        // stranding jobs already sitting in the queue.
        $worker->job('receipts.send', SendReceiptJob::class);
        $worker->job('receipts.flaky', FlakyJob::class);
    }
}
