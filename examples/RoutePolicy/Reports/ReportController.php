<?php

declare(strict_types=1);

namespace Examples\RoutePolicy\Reports;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

final class ReportController
{
    public function index(Request $request): Response
    {
        return Response::json(['report' => $request->path()]);
    }
}
