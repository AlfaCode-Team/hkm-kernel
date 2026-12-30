<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Reports;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use Examples\ModuleGraph\LoadLog;

final class ReportsController
{
    public function index(Request $request): Response
    {
        return Response::json(['reports' => [], 'loaded' => LoadLog::$registered]);
    }
}
