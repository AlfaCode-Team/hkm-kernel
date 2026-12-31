<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Http;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** A thin project endpoint that needs no module at all. */
final class PingController
{
    public function ping(Request $request): Response
    {
        return Response::json(['pong' => true]);
    }
}
