<?php

declare(strict_types=1);

namespace Examples\RoutePolicy\Http;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** A project route: the project's own, so no route policy ever filters it. */
final class HealthController
{
    public function health(Request $request): Response
    {
        return Response::json(['healthy' => true]);
    }
}
