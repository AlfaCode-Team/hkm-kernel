<?php

declare(strict_types=1);

namespace Examples\Events;

/** Stands in for a downstream system that is down: every call fails. */
final class UnreachableBillingClient implements BillingClient
{
    public function openAccount(int $patientId): void
    {
        throw new \RuntimeException('billing system unreachable');
    }
}
