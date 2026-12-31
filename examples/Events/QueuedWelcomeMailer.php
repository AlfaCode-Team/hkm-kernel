<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\QueuePort;

/** Sends nothing itself: queues the e-mail, so a slow mail server never slows the request. */
final class QueuedWelcomeMailer implements WelcomeMailer
{
    public function __construct(private readonly QueuePort $queue) {}

    public function welcome(int $patientId, string $name): void
    {
        $this->queue->push('mail.welcome', ['patient' => $patientId, 'name' => $name], 'mail');
    }
}
