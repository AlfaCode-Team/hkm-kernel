<?php

declare(strict_types=1);

namespace Examples\Migrations;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Support\Paths;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.migrations'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void
    {
        // The same file the app's DatabasePort opens (var/app.sqlite), and the
        // migrations shipped in this folder — the schema versioned beside the code.
        $container->bind(SchemaMigrator::class, static fn() => new SchemaMigrator(
            Paths::var('app.sqlite'),
            __DIR__ . '/migrations',
        ));
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
