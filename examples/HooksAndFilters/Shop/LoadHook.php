<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;
use Examples\HooksAndFilters\Trace;

/**
 * after.load: the route is matched and the request's ModuleContainer is built,
 * so this stage can resolve module services. Good for: rebinding a port per
 * tenant, loading the current user's settings.
 */
final class LoadHook implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        $state = $request->container() !== null ? 'container ready' : 'no container';

        return $next(Trace::add($request, 'after.load (' . $state . ')'));
    }
}
