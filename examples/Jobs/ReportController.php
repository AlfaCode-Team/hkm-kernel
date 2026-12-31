<?php

declare(strict_types=1);

namespace Examples\Jobs;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\QueuePort;

/**
 * The request only QUEUES the work and answers 202 at once; a worker process
 * does it later. A slow report never holds a web request open.
 */
final class ReportController
{
    public function __construct(
        private readonly QueuePort $queue,
        private readonly ReportStore $reports,
    ) {}

    public function index(Request $request): Response
    {
        return Response::json([
            'queued'  => $this->queue->size('reports'),
            'reports' => $this->reports->all(),
        ]);
    }

    public function queue(Request $request): Response
    {
        $name = $request->string('name', 'monthly');

        // The job NAME declared in module.json jobs[], not a class: the worker
        // maps it to the handler class and to its retry strategy.
        $id = $this->queue->push('reports.build', ['name' => $name], 'reports');

        return Response::json(['queued' => $id, 'job' => 'reports.build', 'name' => $name], 202);
    }

    public function flaky(Request $request): Response
    {
        $id = $this->queue->push('reports.flaky', ['name' => 'export'], 'reports');

        return Response::json(['queued' => $id, 'job' => 'reports.flaky'], 202);
    }
}
