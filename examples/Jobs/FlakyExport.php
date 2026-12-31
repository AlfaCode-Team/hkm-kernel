<?php

declare(strict_types=1);

namespace Examples\Jobs;

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\{JobPayload, JobResult};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\Contracts\JobContract;

/**
 * A job whose downstream is always down. Throwing tells the worker "retry me":
 * it is released with the delay of its declared retry strategy until its
 * attempts run out, then failed() runs and the job is dead-lettered.
 */
final class FlakyExport implements JobContract
{
    public function __construct(private readonly ReportStore $reports) {}

    public function handle(JobPayload $payload): JobResult
    {
        throw new \RuntimeException('export target unreachable');
    }

    /** Last chance to record the failure where people will see it. */
    public function failed(JobPayload $payload, \Throwable $e): void
    {
        $this->reports->record((string) ($payload->data()['name'] ?? 'export'), 'failed', $e->getMessage());
    }
}
