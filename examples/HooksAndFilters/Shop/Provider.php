<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.hooks.shop'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void {}

    /**
     * Runs ONCE when the kernel starts serving, not per request.
     *
     * Hooks are GLOBAL: they run for every route of every module.
     * Filters are OPT-IN: a route runs one only if it names the alias.
     */
    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        $http->hook('after.security', GateHook::class);
        $http->hook('after.load', LoadHook::class);
        // Registered inner-first on purpose: priority, not call order, decides.
        $http->hook('after.execute', InnerExecuteHook::class, priority: 20);
        $http->hook('after.execute', OuterExecuteHook::class, priority: 10);

        // The aliases module.json promises in "providesFilters".
        $http->filter('stamp', StampFilter::class);
        $http->filter('throttle', ThrottleFilter::class);
    }
}
