<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Http;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** Project controller: each action says which route answered. */
final class SiteController
{
    public function ping(Request $request): Response
    {
        return Response::json(['pong' => true]);
    }

    public function shared(Request $request): Response
    {
        return Response::json(['site' => 'shared']);
    }

    public function exact(Request $request): Response
    {
        return Response::json(['site' => 'exact']);
    }

    public function wildcard(Request $request): Response
    {
        return Response::json(['site' => 'wildcard']);
    }

    public function subdomain(Request $request): Response
    {
        return Response::json(['site' => 'subdomain']);
    }
}
