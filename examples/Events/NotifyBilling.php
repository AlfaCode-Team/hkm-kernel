<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Events\Contracts\{EventListenerContract, IntegrationEventContract};

/** Subscribed to patient.discharged only — and, with billing down, it always fails. */
final class NotifyBilling implements EventListenerContract
{
    public function __construct(private readonly BillingClient $billing) {}

    public function handle(IntegrationEventContract $event): void
    {
        $this->billing->openAccount((int) $event->payload()['id']);
    }
}
