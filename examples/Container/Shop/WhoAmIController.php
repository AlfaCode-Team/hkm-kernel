<?php

declare(strict_types=1);

namespace Examples\Container\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;

/**
 * Identity is bound by the kernel into every request container (a guest when
 * nobody is signed in), so any service can type-hint it: no global "current user".
 */
final class WhoAmIController
{
    public function __construct(private readonly Identity $identity) {}

    public function show(Request $request): Response
    {
        return Response::json(['user' => $this->identity->userId, 'guest' => $this->identity->isGuest()]);
    }
}
