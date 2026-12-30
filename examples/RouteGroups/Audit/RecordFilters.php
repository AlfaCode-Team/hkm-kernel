<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Audit;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;

/**
 * A route filter that writes down which filters ran, in order, as a response
 * header. It makes the filter list a group built visible from outside.
 */
final class RecordFilters implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        $response = $next($request);

        // RouteFilterStage puts the route's whole filter list on the request.
        $active = (array) $request->attribute('active_filters', []);

        return $response->withHeader('X-Filters', implode(',', $active));
    }
}
