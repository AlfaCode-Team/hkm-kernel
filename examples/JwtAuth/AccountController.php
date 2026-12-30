<?php

declare(strict_types=1);

namespace Examples\JwtAuth;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

final class AccountController
{
    /** Public: listed in JwtLayer's public prefixes, so no token needed. */
    public function status(Request $request): Response
    {
        return Response::json(['status' => 'up']);
    }

    /** Protected: the identity is the one decoded from the token. */
    public function me(Request $request): Response
    {
        $identity = $request->identity();

        return Response::json([
            'user'   => $identity?->userId,
            'tenant' => $identity?->tenantId,
            'roles'  => $identity?->roles,
        ]);
    }

    /** Authentication happened in the layer; authorisation for THIS action is checked here. */
    public function stats(Request $request): Response
    {
        if (!($request->identity()?->hasRole('admin') ?? false)) {
            return Response::json(['error' => ['code' => 'auth.forbidden', 'message' => 'Admins only.']], 403);
        }

        return Response::json(['users' => 42]);
    }
}
