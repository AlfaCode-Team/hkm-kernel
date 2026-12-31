<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;
use Examples\HooksAndFilters\Trace;

/**
 * after.security: runs right after the gateway let the request in, BEFORE any
 * route is matched. So it sees every request, even ones that will be 404s.
 * Good for: request logging, maintenance mode, tenant detection.
 */
final class GateHook implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        $response = $next(Trace::add($request, 'after.security'));

        return $response->withHeader('X-Gate', 'seen');
    }
}
