<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;
use Examples\HooksAndFilters\Trace;

/** after.execute, priority 20: closest to the controller. */
final class InnerExecuteHook implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        return $next(Trace::add($request, 'after.execute:20'));
    }
}
