<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** Shows what ran before it: the trace, and the filters the kernel applied. */
final class ShopController
{
    public function show(Request $request): Response
    {
        return Response::json([
            'trace'   => $request->attribute('trace', []),
            'filters' => $request->attribute('active_filters', []),
        ]);
    }
}
