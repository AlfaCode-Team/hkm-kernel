<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Events\Contracts\{EventListenerContract, IntegrationEventContract};

/**
 * Subscribed to patient.registered only. Not bound by name anywhere: the bus
 * autowires it from the request's module container, where register() bound
 * the WelcomeMailer it needs.
 */
final class SendWelcomeMessage implements EventListenerContract
{
    public function __construct(private readonly WelcomeMailer $mailer) {}

    public function handle(IntegrationEventContract $event): void
    {
        $this->mailer->welcome((int) $event->payload()['id'], (string) $event->payload()['name']);
    }
}
