<?php

declare(strict_types=1);

namespace Examples\Events;

final class PatientRegistered extends PatientDomainEvent
{
    public function toIntegrationEvent(): PatientEvent
    {
        return new PatientEvent('patient.registered', ['id' => $this->patientId, 'name' => $this->name]);
    }
}
