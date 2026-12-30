<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Database\TransactionManager;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\{DomainEventCollector, EventBus};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{DatabasePort, QueuePort};

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.events'; }

    public function requires(): array { return []; }

    public function exposes(): array { return []; }

    /** Per request: the service, and the dependencies the LISTENERS need. */
    public function register(ModuleContainer $container): void
    {
        $container->bind(PatientService::class, static function ($c): PatientService {
            $db = $c->make(DatabasePort::class);
            PatientsSchema::install($db); // first use of a fresh database creates the tables

            // TransactionManager, DomainEventCollector and EventBus are the
            // kernel's request-scoped services: no binding of ours needed.
            return new PatientService(
                $db,
                $c->make(TransactionManager::class),
                $c->make(DomainEventCollector::class),
                $c->make(EventBus::class),
            );
        });

        $container->bind(WelcomeMailer::class, static fn($c) => new QueuedWelcomeMailer($c->make(QueuePort::class)));
        $container->bind(BillingClient::class, static fn() => new UnreachableBillingClient());
    }

    /** Once per process: who listens to what. Order within a name is call order. */
    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void
    {
        $events->subscribe('patient.registered', SendWelcomeMessage::class);
        $events->subscribe('patient.discharged', NotifyBilling::class);
        $events->subscribe(EventBus::ALL, AuditTrail::class);
    }
}
