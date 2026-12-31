<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;
use Examples\HooksAndFilters\Trace;

/**
 * after.execute, priority 10. Lower priority = further OUT in the onion: it
 * runs before priority 20 on the way in, after it on the way out. It receives
 * the controller's Response and can decorate it.
 */
final class OuterExecuteHook implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        $response = $next(Trace::add($request, 'after.execute:10'));

        return $response->withHeader('X-Controller-Status', (string) $response->status());
    }
}
