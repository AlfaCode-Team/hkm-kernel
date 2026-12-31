<?php

declare(strict_types=1);

namespace Examples\RouteLabels;

use AlfacodeTeam\PhpServicePlatform\Kernel\Events\Contracts\{EventListenerContract, IntegrationEventContract};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;
use AlfacodeTeam\PhpServicePlatform\Kernel\Routing\Labels\RouteEmittedEvent;

/**
 * Receives what an "emits" label publishes: a RouteEmittedEvent named after the
 * label, carrying the route, status, params, user, tenant and correlation id.
 * The controller never dispatched anything: the route's declaration did.
 * Autowired by the EventBus from the request container (CachePort comes from the core).
 */
final class InvoiceCreatedListener implements EventListenerContract
{
    public function __construct(private readonly CachePort $cache) {}

    public function handle(IntegrationEventContract $event): void
    {
        if (!$event instanceof RouteEmittedEvent) {
            return;
        }

        (new Ledger($this->cache))->append('events', [
            'name'          => $event->name(),
            'route'         => $event->route,
            'status'        => $event->status,
            'correlationId' => $event->correlationId,
        ]);
    }
}
