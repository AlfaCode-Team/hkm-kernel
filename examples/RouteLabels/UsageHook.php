<?php

declare(strict_types=1);

namespace Examples\RouteLabels;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * An after.execute hook that installs the metric sink as the `usage` request
 * attribute. after.execute hooks sit OUTSIDE the label stage, so the attribute
 * is there by the time the labels are applied. (A metering plugin does this.)
 */
final class UsageHook implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        $cache = $request->container()?->make(CachePort::class);

        return $cache instanceof CachePort
            ? $next($request->withAttribute('usage', new UsageCounter(new Ledger($cache))))
            : $next($request);
    }
}
