<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;
use Examples\HooksAndFilters\Trace;

/**
 * Route filter "stamp". The shop module puts it on ALL its routes at once with
 * module.json "routeFilters", rather than repeating it on each route.
 */
final class StampFilter implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        return $next(Trace::add($request, 'filter:stamp'))->withHeader('X-Stamp', 'shop');
    }
}
