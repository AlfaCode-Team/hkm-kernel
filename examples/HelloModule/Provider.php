<?php

declare(strict_types=1);

namespace Examples\HelloModule;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;

/**
 * The module's entry point. module.json (next to this file) declares WHAT the
 * module is and its routes; this class says HOW its services are built.
 */
final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.hello'; }

    public function requires(): array { return []; }

    public function exposes(): array { return [Greeter::class]; }

    /** Runs only for a request whose route belongs to this module. */
    public function register(ModuleContainer $container): void
    {
        $container->bind(Greeter::class, static fn() => new Greeter());
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
