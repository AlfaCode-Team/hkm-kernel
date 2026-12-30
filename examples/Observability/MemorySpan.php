<?php

declare(strict_types=1);

namespace Examples\Observability;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\Span;

final class MemorySpan implements Span
{
    /** @var array<string, string|int|float|bool> */
    public array $attributes = [];

    public string $error = '';

    public bool $ended = false;

    public function __construct(
        public readonly string $name,
        public readonly string $traceId,
        public readonly string $spanId,
    ) {}

    public function setAttribute(string $key, string|int|float|bool $value): void
    {
        $this->attributes[$key] = $value;
    }

    public function setAttributes(array $attributes): void
    {
        foreach ($attributes as $key => $value) {
            $this->setAttribute($key, $value);
        }
    }

    public function recordException(\Throwable $e): void
    {
        $this->error = $e->getMessage();
    }

    public function setError(string $description = ''): void
    {
        $this->error = $description;
    }

    public function end(): void
    {
        $this->ended = true;
    }

    /** W3C trace context: version-traceid-spanid-flags. */
    public function traceparent(): string
    {
        return '00-' . $this->traceId . '-' . $this->spanId . '-01';
    }
}
