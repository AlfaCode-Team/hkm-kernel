<?php

declare(strict_types=1);

namespace Examples\Observability;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{Span, TracerPort};

/**
 * A TracerPort that keeps spans in an array. It does the one thing that makes
 * distributed tracing work: an inbound `traceparent` decides the trace id, so
 * this service's spans join the caller's trace instead of starting a new one.
 */
final class MemoryTracer implements TracerPort
{
    /** @var list<MemorySpan> */
    public array $spans = [];

    private ?string $traceId = null;

    public function start(string $name, array $attributes = []): Span
    {
        $this->traceId ??= bin2hex(random_bytes(16));

        $span = new MemorySpan($name, $this->traceId, bin2hex(random_bytes(8)));
        $span->setAttributes($attributes);

        return $this->spans[] = $span;
    }

    public function measure(string $name, callable $work, array $attributes = []): mixed
    {
        $span = $this->start($name, $attributes);

        try {
            return $work($span);
        } catch (\Throwable $e) {
            $span->recordException($e);
            throw $e;
        } finally {
            $span->end();
        }
    }

    /** Malformed or empty values are ignored — the port leaves that to the adapter. */
    public function continueFrom(string $traceparent): void
    {
        if (preg_match('/^00-([0-9a-f]{32})-[0-9a-f]{16}-[0-9a-f]{2}$/', $traceparent, $m) === 1) {
            $this->traceId = $m[1];
        }
    }

    public function traceparent(): string
    {
        $current = end($this->spans);

        return $current === false ? '' : $current->traceparent();
    }

    public function span(string $name): ?MemorySpan
    {
        foreach ($this->spans as $span) {
            if ($span->name === $name) {
                return $span;
            }
        }

        return null;
    }
}
