<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Events\Contracts\DomainEventContract;

/**
 * A domain event: a fact recorded INSIDE the transaction. It waits in the
 * DomainEventCollector until the service knows the commit succeeded, and only
 * then becomes an integration event on the bus.
 */
abstract class PatientDomainEvent implements DomainEventContract
{
    public function __construct(public readonly int $patientId, public readonly string $name) {}

    abstract public function toIntegrationEvent(): PatientEvent;
}
