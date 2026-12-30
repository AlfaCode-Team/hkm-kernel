<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{DatabasePort, QueuePort};

final class PatientController
{
    public function __construct(
        private readonly PatientService $patients,
        private readonly DatabasePort $db,
        private readonly QueuePort $queue,
    ) {}

    public function register(Request $request): Response
    {
        if (!$request->filled('name')) {
            return Response::unprocessable(['name' => 'The name field is required.']);
        }

        return Response::json($this->patients->register($request->string('name')), 201);
    }

    public function discharge(Request $request, string $id): Response
    {
        $result = $this->patients->discharge((int) $id);

        return $result === null ? Response::notFound() : Response::json($result);
    }

    /** What the listeners did: the audit trail (wildcard) and the queued welcome e-mails. */
    public function activity(Request $request): Response
    {
        return Response::json([
            'audit'         => array_column($this->db->query('SELECT event FROM audit_log ORDER BY id'), 'event'),
            'welcomeQueued' => $this->queue->size('mail'),
        ]);
    }
}
