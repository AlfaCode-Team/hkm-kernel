<?php

declare(strict_types=1);

namespace Examples\FileQueue;

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\Contracts\JobContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\{JobPayload, JobResult};

/** A job whose dependency is down: it always throws, so the worker must retry it. */
final class FlakyJob implements JobContract
{
    public function __construct(private readonly Outbox $outbox) {}

    public function handle(JobPayload $payload): JobResult
    {
        throw new \RuntimeException('payment gateway unavailable');
    }

    /** Called by the worker once the job is out of attempts. */
    public function failed(JobPayload $payload, \Throwable $e): void
    {
        $this->outbox->gaveUp($payload->jobId());
    }
}
