<?php

declare(strict_types=1);

namespace Examples\Jobs;

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\{JobPayload, JobResult};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\Contracts\JobContract;

/**
 * The happy job. It runs in the worker, in a container built for its module —
 * so ReportStore (bound in register()) is injected exactly as in a controller.
 */
final class BuildReport implements JobContract
{
    public function __construct(private readonly ReportStore $reports) {}

    public function handle(JobPayload $payload): JobResult
    {
        $name = (string) ($payload->data()['name'] ?? 'unnamed');
        $this->reports->record($name, 'built');

        return JobResult::success(['name' => $name]);
    }

    public function failed(JobPayload $payload, \Throwable $e): void
    {
        $this->reports->record((string) ($payload->data()['name'] ?? 'unnamed'), 'failed', $e->getMessage());
    }
}
