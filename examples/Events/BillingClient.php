<?php

declare(strict_types=1);

namespace Examples\Events;

/** A listener dependency, bound in Provider::register(). */
interface BillingClient
{
    public function openAccount(int $patientId): void;
}
