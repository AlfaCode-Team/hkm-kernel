<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Events\Contracts\IntegrationEventContract;

/**
 * The integration event other modules subscribe to. Primitives only (a name, a
 * version, an array), so a listener never depends on this module's classes.
 */
final class PatientEvent implements IntegrationEventContract
{
    /** @param array<string, mixed> $payload */
    public function __construct(private readonly string $name, private readonly array $payload) {}

    public function name(): string { return $this->name; }

    public function version(): string { return '1.0'; }

    public function payload(): array { return $this->payload; }
}
