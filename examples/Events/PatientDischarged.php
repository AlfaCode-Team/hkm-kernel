<?php

declare(strict_types=1);

namespace Examples\Events;

final class PatientDischarged extends PatientDomainEvent
{
    public function toIntegrationEvent(): PatientEvent
    {
        return new PatientEvent('patient.discharged', ['id' => $this->patientId, 'name' => $this->name]);
    }
}
