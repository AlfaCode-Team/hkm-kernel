<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Audit;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

/**
 * Provides two route filter aliases. A route (or a group) opts into a filter
 * by naming its alias in `filters`; the kernel refuses to start serving if a
 * route names an alias nobody registered.
 */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.audit'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void {}

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        $http->filter('audit', RecordFilters::class);
        $http->filter('staff', RecordFilters::class);
    }
}
