<?php

declare(strict_types=1);

namespace Examples\RouteLabels;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;
use AlfacodeTeam\PhpServicePlatform\Kernel\Routing\Labels\AuditLabelSink;

/** Installs the three sinks. Without them the labels are inert: no error, nothing recorded. */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.labels'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void
    {
        // PUBLIC bind(): the kernel's label stage resolves it from outside this
        // module's scope. A bindInternal() sink would be unreachable, so inert.
        $container->bind(AuditLabelSink::class, static fn($c) => new AuditTrail(new Ledger($c->make(CachePort::class))));
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        $http->hook('after.execute', UsageHook::class, priority: 90);
        $events->subscribe('invoice.created', InvoiceCreatedListener::class);
    }
}
