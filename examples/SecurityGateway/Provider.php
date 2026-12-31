<?php

declare(strict_types=1);

namespace Examples\SecurityGateway;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;

final class Provider implements ModuleContract
{
    /**
     * How many times register() ran. Exists ONLY so the test can prove a denied
     * request never loads this module. Real modules keep no static state.
     */
    public static int $registrations = 0;

    public function solves(): string { return 'example.invoices'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    public function register(ModuleContainer $container): void
    {
        self::$registrations++;

        // Identity is bound per request by the kernel (a guest when no layer
        // resolved one). Internal: nothing outside this module may reach it.
        $container->bindInternal(InvoiceRepository::class, static fn($c) => new InvoiceRepository(
            $c->make(DatabasePort::class),
            $c->make(Identity::class),
        ));
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
