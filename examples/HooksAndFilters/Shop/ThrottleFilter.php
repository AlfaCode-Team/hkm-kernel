<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Http\Contracts\HttpStageContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;
use Examples\HooksAndFilters\Trace;

/**
 * Route filter "throttle:MAX,MINUTES" — configured PER ROUTE in module.json.
 *
 * The kernel parses the arguments once at boot and hands them over as the
 * `filter_args` attribute, keyed by alias. The stage itself is built once and
 * shared by every request, so it keeps NO state of its own: the count lives in
 * the CachePort (an array in the test, files when served, Redis in production).
 */
final class ThrottleFilter implements HttpStageContract
{
    public function handle(Request $request, callable $next): Response
    {
        [$max, $minutes] = array_map('intval', $request->attribute('filter_args')['throttle'] ?? ['60', '1']) + [60, 1];

        $cache = $request->container()?->make(CachePort::class);
        $key   = 'throttle:' . $request->method() . ':' . $request->path();
        $hits  = $cache instanceof CachePort ? $cache->increment($key) : 1;

        if ($hits === 1 && $cache instanceof CachePort) {
            $cache->set($key, 1, $minutes * 60);   // start the window on the first hit
        }

        if ($hits > $max) {
            return Response::tooManyRequests('Slow down: ' . $max . ' requests per ' . $minutes . ' minute(s).', retryAfter: $minutes * 60);
        }

        $response = $next(Trace::add($request, 'filter:throttle'));

        return $response->withHeader('X-RateLimit-Remaining', (string) ($max - $hits));
    }
}
