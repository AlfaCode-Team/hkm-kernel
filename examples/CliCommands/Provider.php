<?php

declare(strict_types=1);

namespace Examples\CliCommands;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.cli'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void {}

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        // Two ways to register a command with dependencies:

        // 1. A class-string: built through the core container on first CLI use,
        //    which autowires StockLedger and its CachePort.
        $cli->command(StockAddCommand::class);

        // 2. defer(): build the instance yourself, and only when the CLI is
        //    actually used — an HTTP request never pays for it.
        $cli->defer(static function (CliPipeline $cli): void {
            $cli->command(new StockShowCommand(new StockLedger($cli->container()->make(CachePort::class))));
        });

        // GreetCommand is not here: module.json commands[] registers it.
    }
}
