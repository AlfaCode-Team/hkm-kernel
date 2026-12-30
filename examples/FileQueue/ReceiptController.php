<?php

declare(strict_types=1);

namespace Examples\FileQueue;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\QueuePort;

/**
 * The producer side: the request only QUEUES the work and answers at once.
 * A worker process (app/worker/run.php) does it later.
 */
final class ReceiptController
{
    public function __construct(
        private readonly QueuePort $queue,
        private readonly Outbox $outbox,
    ) {}

    /** POST /receipts?to=ada@example.test */
    public function queue(Request $request): Response
    {
        $to = (string) $request->query('to', $request->input('to', 'someone@example.test'));

        // The job NAME, not the class: the worker maps it through module.json.
        $id = $this->queue->push('receipts.send', ['to' => $to]);

        return Response::json(['queued' => $id], 202);
    }

    /** POST /receipts/flaky — a job that always fails, to watch the retries. */
    public function flaky(Request $request): Response
    {
        return Response::json(['queued' => $this->queue->push('receipts.flaky', ['order' => 7])], 202);
    }

    /** GET /receipts — what is waiting, and what the worker has done. */
    public function status(Request $request): Response
    {
        return Response::json([
            'waiting'   => $this->queue->size(),
            'deadLetter'=> $this->queue->size('default.failed'),
            'sent'      => $this->outbox->sent(),
            'gaveUp'    => $this->outbox->abandoned(),
        ]);
    }
}
