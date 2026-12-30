<?php

declare(strict_types=1);

namespace Examples\RouteLabels;

use AlfacodeTeam\PhpServicePlatform\Kernel\Routing\Labels\AuditLabelSink;

/**
 * The sink for "audit" labels. The kernel calls record() with the action name
 * and meta it builds itself: method, route template, status, correlation id,
 * and every route parameter as param.<name>.
 *
 * It refuses "invoice.void" on purpose, to show that a failing sink is caught
 * and logged: the void already happened, and the client still gets its 200.
 */
final class AuditTrail implements AuditLabelSink
{
    public function __construct(private readonly Ledger $ledger) {}

    public function record(string $action, array $meta): void
    {
        if ($action === 'invoice.void') {
            throw new \RuntimeException('audit store is read-only for voids');
        }

        $this->ledger->append('audit', ['action' => $action] + $meta);
    }
}
