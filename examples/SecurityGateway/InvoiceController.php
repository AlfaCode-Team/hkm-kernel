<?php

declare(strict_types=1);

namespace Examples\SecurityGateway;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

final class InvoiceController
{
    public function __construct(private readonly InvoiceRepository $invoices) {}

    /** The tenant's invoices — the repository scopes them, not this action. */
    public function index(Request $request): Response
    {
        return Response::json(['invoices' => $this->invoices->all()]);
    }

    /** The identity ApiKeyLayer resolved, as it arrives at the controller. */
    public function whoami(Request $request): Response
    {
        $identity = $request->identity();

        return Response::json([
            'user'   => $identity?->userId,
            'tenant' => $identity?->tenantId,
            'roles'  => $identity?->roles,
        ]);
    }

    /** Guarded by RequireRoleLayer: only an admin ever reaches this line. */
    public function report(Request $request): Response
    {
        return Response::json(['report' => 'all invoices, all tenants']);
    }
}
