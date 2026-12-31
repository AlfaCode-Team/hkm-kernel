<?php

declare(strict_types=1);

namespace Examples\Migrations;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/**
 * Migrations over HTTP, so the served example can be driven from curl. A real
 * application runs them from a deploy step (the CLI), never from a public route.
 */
final class MigrationsController
{
    public function __construct(private readonly SchemaMigrator $migrator) {}

    public function status(Request $request): Response
    {
        return Response::json([
            'migrations' => $this->migrator->status(),
            'tables'     => $this->migrator->tables(),
        ]);
    }

    public function run(Request $request): Response
    {
        $result = $this->migrator->engine()->run();

        return Response::json([
            'summary' => $result->summary(),
            'applied' => $result->applied,
            'batch'   => $result->batch,
            'tables'  => $this->migrator->tables(),
        ]);
    }

    public function rollback(Request $request): Response
    {
        $result = $this->migrator->engine()->rollback(max(1, $request->integer('steps', 1)));

        return Response::json([
            'summary'    => $result->summary(),
            'rolledBack' => $result->rolledBack,
            'tables'     => $this->migrator->tables(),
        ]);
    }
}
