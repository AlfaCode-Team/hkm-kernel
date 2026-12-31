<?php

declare(strict_types=1);

namespace Examples\RouteLabels;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * Plain business code: not one line of auditing, counting or event publishing.
 * All three are declared on the routes in module.json.
 */
final class InvoiceController
{
    public function __construct(private readonly CachePort $cache) {}

    public function create(Request $request): Response
    {
        $amount = (int) $request->input('amount', 0);

        // A 4xx means the thing did not happen, so no label is applied.
        if ($amount <= 0) {
            return Response::unprocessable(['amount' => 'A positive amount is required.']);
        }

        return Response::json(['id' => 1, 'amount' => $amount], 201);
    }

    public function show(Request $request, string $id): Response
    {
        return Response::json(['id' => (int) $id, 'amount' => 2500]);
    }

    public function void(Request $request, string $id): Response
    {
        return Response::json(['id' => (int) $id, 'voided' => true]);
    }

    /** Read back what the sinks recorded (this route carries no labels itself). */
    public function ledger(Request $request): Response
    {
        return Response::json((new Ledger($this->cache))->all());
    }
}
