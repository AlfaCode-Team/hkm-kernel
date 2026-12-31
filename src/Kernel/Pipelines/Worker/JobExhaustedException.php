<?php

declare(strict_types=1);

namespace AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker;

/**
 * A job failed on its last allowed attempt and its failed() hook has run.
 *
 * Internal to the worker: it carries the job's own error (as `previous`) from
 * the run to the place that decides the queue verb, so an exhausted job reaches
 * QueuePort::fail() — the dead-letter store — instead of being acked away.
 */
final class JobExhaustedException extends \RuntimeException
{
    public function __construct(public readonly JobPayload $payload, \Throwable $previous)
    {
        parent::__construct(sprintf(
            'Job [%s] (id %s) exhausted its attempts: %s',
            $payload->jobClass(),
            $payload->jobId() !== '' ? $payload->jobId() : '?',
            $previous->getMessage(),
        ), 0, $previous);
    }
}
