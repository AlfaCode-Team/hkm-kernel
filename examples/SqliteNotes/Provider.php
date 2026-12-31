<?php

declare(strict_types=1);

namespace Examples\SqliteNotes;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\ModuleContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Contracts\ModuleContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Database\TransactionManager;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\EventBus;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\HttpPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

final class Provider implements ModuleContract
{
    public function solves(): string { return 'example.notes'; }

    public function requires(): array { return []; }

    public function exposes(): array { return [NoteService::class]; }

    public function register(ModuleContainer $container): void
    {
        // Internal: no other module may reach the repository, only the service.
        $container->bindInternal(NoteRepository::class, static function ($c): NoteRepository {
            $db = $c->make(DatabasePort::class);
            NotesSchema::install($db); // first use of a fresh database creates the tables

            return new NoteRepository($db);
        });

        // TransactionManager is request-scoped and supplied by the kernel; it
        // wraps the same DatabasePort, so begin/commit reach the real SQLite.
        $container->bind(NoteService::class, static fn($c) => new NoteService(
            $c->make(NoteRepository::class),
            $c->make(TransactionManager::class),
        ));
    }

    public function boot(HttpPipeline $http, CliPipeline $cli, WorkerPipeline $worker, EventBus $events): void {}
}
