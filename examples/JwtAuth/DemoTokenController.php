<?php

declare(strict_types=1);

namespace Examples\JwtAuth;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/**
 * DEMO ONLY — never ship this. It hands a signed token to anyone who asks, so
 * the example can be tried with curl without building a login. A real project
 * mints tokens only after checking a password (or another credential).
 *
 * Wired as a project route in app/bootstrap/app.php, not in the module, so the
 * module itself stays free of it; JwtLayer lists /dev/token as public.
 */
final class DemoTokenController
{
    /** GET /dev/token?user=alice&tenant=acme&role=admin */
    public function issue(Request $request): Response
    {
        $roles = ['user'];
        if ($request->input('role') === 'admin') {
            $roles[] = 'admin';
        }

        $token = JwtTokens::issue(
            (string) env('JWT_SECRET'),
            (string) $request->input('user', 'alice'),
            (string) $request->input('tenant', 'acme'),
            $roles,
            time(),
        );

        return Response::json(['token' => $token, 'expires_in' => 900]);
    }
}
