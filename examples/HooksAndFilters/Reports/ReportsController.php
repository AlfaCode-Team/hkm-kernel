<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Reports;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

final class ReportsController
{
    public function daily(Request $request): Response
    {
        return Response::json([
            'trace'   => $request->attribute('trace', []),
            'filters' => $request->attribute('active_filters', []),
        ]);
    }
}
