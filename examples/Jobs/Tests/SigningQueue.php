<?php

declare(strict_types=1);

namespace Examples\Jobs\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\JobPayload;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\QueuePort;

/**
 * An in-memory QueuePort that does what a production adapter must do when the
 * worker has a secret: stamp JobPayload::sign() onto every envelope at push().
 *
 * It counts attempts as QueuePort says to — the runs before this one, so a
 * fresh job pops with 0 — and adds one on release(), so a job with maxAttempts 3
 * runs exactly three times. A release delay is RECORDED rather than waited for —
 * the test checks the delay the worker asked for without sleeping.
 */
final class SigningQueue implements QueuePort
{
    /** @var array<string, list<array<string, mixed>>> queue => envelopes */
    public array $ready = [];

    /** @var list<array{job: string, delay: int, attempts: int}> */
    public array $released = [];

    /** @var list<array{job: string, reason: string}> */
    public array $deadLetters = [];

    /** @var list<string> */
    public array $acked = [];

    private int $sequence = 0;

    public function __construct(private readonly string $secret = '', private readonly int $maxAttempts = 3) {}

    public function push(string $jobClass, array $payload, string $queue = 'default', int $delay = 0): string
    {
        $id = 'job-' . (++$this->sequence);

        $this->ready[$queue][] = [
            'id' => $id, 'job' => $jobClass, 'data' => $payload, 'queue' => $queue, 'attempts' => 0,
            'signature' => $this->secret === ''
                ? ''
                : JobPayload::sign($this->secret, $id, $jobClass, $payload, $queue, $this->maxAttempts),
        ];

        return $id;
    }

    public function later(int $seconds, string $jobClass, array $payload, string $queue = 'default'): string
    {
        return $this->push($jobClass, $payload, $queue, $seconds);
    }

    public function size(string $queue = 'default'): int
    {
        return count($this->ready[$queue] ?? []);
    }

    public function pop(string $queue = 'default'): ?JobPayload
    {
        $next = array_shift($this->ready[$queue]);
        if ($next === null) {
            return null;
        }

        return new JobPayload(
            jobId: $next['id'], jobClass: $next['job'], data: $next['data'], queue: $queue,
            attempts: $next['attempts'], maxAttempts: $this->maxAttempts,
            enqueuedAt: new \DateTimeImmutable('2026-01-01 00:00:00'), signature: $next['signature'],
        );
    }

    public function ack(JobPayload $payload): void
    {
        $this->acked[] = $payload->jobClass();
    }

    /** Back on the queue with one more attempt counted (the signature does not cover attempts). */
    public function release(JobPayload $payload, int $delay = 0): void
    {
        $this->released[] = ['job' => $payload->jobClass(), 'delay' => $delay, 'attempts' => $payload->attempts() + 1];

        $this->ready[$payload->queue()][] = [
            'id' => $payload->jobId(), 'job' => $payload->jobClass(), 'data' => $payload->data(),
            'queue' => $payload->queue(), 'attempts' => $payload->attempts() + 1, 'signature' => $payload->signature(),
        ];
    }

    public function fail(JobPayload $payload, ?\Throwable $reason = null): void
    {
        $this->deadLetters[] = ['job' => $payload->jobClass(), 'reason' => (string) $reason?->getMessage()];
    }

    /** Simulate someone editing a queued envelope in transit. */
    public function tamper(string $queue, array $data): void
    {
        $this->ready[$queue][0]['data'] = $data;
    }
}
