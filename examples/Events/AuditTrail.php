<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Events\Contracts\{EventListenerContract, IntegrationEventContract};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

/** Subscribed to EventBus::ALL: it sees every event without knowing their names. */
final class AuditTrail implements EventListenerContract
{
    public function __construct(private readonly DatabasePort $db) {}

    public function handle(IntegrationEventContract $event): void
    {
        $this->db->execute(
            'INSERT INTO audit_log (event, payload) VALUES (:event, :payload)',
            ['event' => $event->name(), 'payload' => json_encode($event->payload(), JSON_THROW_ON_ERROR)],
        );
    }
}
