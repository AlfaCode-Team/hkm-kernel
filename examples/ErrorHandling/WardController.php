<?php

declare(strict_types=1);

namespace Examples\ErrorHandling;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\{GatewayException, SecurityException, ServiceException, ValidationException};
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/**
 * Each action THROWS: no try/catch, no hand-built error JSON. ErrorStage turns
 * every exception into the same envelope:
 *
 *   {"error": {"code": ..., "message": ..., "requestId": ..., ["fields": ...]}}
 */
final class WardController
{
    /** 422 + fields. Severity info: an expected outcome, nobody is paged. */
    public function admit(Request $request): Response
    {
        $name = trim((string) $request->input('name', ''));

        if ($name === '') {
            throw new ValidationException(['name' => 'The patient name is required.']);
        }

        return Response::json(['admitted' => $name], 201);
    }

    /** 422, code = the layer. Severity warning: message shown. */
    public function dispense(Request $request): Response
    {
        throw new ServiceException('Paracetamol is out of stock on this ward.', layer: 'pharmacy');
    }

    /** 409 chosen by the exception itself (HttpStatusAware). */
    public function book(Request $request, string $id): Response
    {
        throw BedTakenException::bed($id);
    }

    /** 401/403/429 come from the code; anything else is a 403. */
    public function records(Request $request): Response
    {
        throw new SecurityException('You may not read records from another ward.', layer: 'ward.access', code: 403);
    }

    /** 502, critical: the message names an internal host, so it is masked. */
    public function lab(Request $request): Response
    {
        throw new GatewayException('Lab system lab-db-01:5432 timed out after 30s', layer: 'lab');
    }

    /** An exception the kernel knows nothing about: 500, critical, masked unless APP_DEBUG. */
    public function crash(Request $request): Response
    {
        throw new \RuntimeException('Connection refused: mysql://root:hunter2@10.0.0.5');
    }
}
