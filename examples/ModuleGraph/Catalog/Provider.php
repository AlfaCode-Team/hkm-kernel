<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Catalog;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use Examples\ModuleGraph\LoadLog;

/** A module with no routes of its own: it exists to serve other modules. */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.catalog'; }

    public function requires(): array { return []; }

    public function exposes(): array { return [ProductCatalog::class]; }

    public function register(ModuleContainer $container): void
    {
        LoadLog::$registered[] = $this->solves();

        // Internal: resolvable only from the catalog scope.
        $container->bindInternal(PriceBook::class, static fn() => new PriceBook());

        // Public: any module that requires example.catalog may resolve it. The
        // closure runs in the catalog scope, so it CAN reach the internal PriceBook.
        $container->bind(ProductCatalog::class, static fn($c) => new CatalogService($c->make(PriceBook::class)));
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
