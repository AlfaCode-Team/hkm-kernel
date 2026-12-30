<?php

declare(strict_types=1);

namespace Examples\SecurityGateway;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;

/**
 * Multi-tenant isolation in one place: every query carries the tenant of the
 * Identity the gateway resolved. A controller cannot forget to filter, because
 * it never chooses the tenant — the credential does.
 */
final class InvoiceRepository
{
    public function __construct(
        private readonly DatabasePort $db,
        private readonly Identity $identity,
    ) {}

    /** @return list<array<string, mixed>> */
    public function all(): array
    {
        return $this->db->query(
            'SELECT * FROM invoices WHERE tenant_id = :tenant',
            ['tenant' => $this->identity->tenantId],
        );
    }
}
