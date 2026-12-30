<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;

/**
 * Appends one step to the request's `trace` attribute. Every hook and filter in
 * this example calls it on the way IN, so a controller can show the order the
 * pipeline ran them in. Requests are immutable: withAttribute() returns a copy.
 */
final class Trace
{
    public static function add(Request $request, string $step): Request
    {
        $trace   = (array) $request->attribute('trace', []);
        $trace[] = $step;

        return $request->withAttribute('trace', $trace);
    }
}
