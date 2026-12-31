<?php

declare(strict_types=1);

namespace Examples\FileQueue;

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\Contracts\JobContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\{JobPayload, JobResult};

/** A job that succeeds. Its Outbox comes from the module's own container. */
final class SendReceiptJob implements JobContract
{
    public function __construct(private readonly Outbox $outbox) {}

    public function handle(JobPayload $payload): JobResult
    {
        $this->outbox->send((string) $payload->data()['to']);

        return JobResult::success();
    }

    public function failed(JobPayload $payload, \Throwable $e): void
    {
        $this->outbox->gaveUp($payload->jobId());
    }
}
