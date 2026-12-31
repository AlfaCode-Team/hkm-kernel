<?php

declare(strict_types=1);

namespace Examples\SecurityGateway;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Contracts\SecurityLayerContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\SecurityVerdict;

/**
 * Authorisation, as a SECOND layer: paths under $prefix need $role.
 *
 * It does no authentication of its own. It reads the Identity an earlier layer
 * (ApiKeyLayer) resolved — the gateway attaches it to the request before calling
 * the next layer. Who-are-you and what-may-you-do stay separate classes.
 */
final class RequireRoleLayer implements SecurityLayerContract
{
    public function __construct(
        private readonly string $prefix,
        private readonly string $role,
    ) {}

    public function check(Request $request): SecurityVerdict
    {
        $path = $request->path();

        if ($path !== $this->prefix && !str_starts_with($path, rtrim($this->prefix, '/') . '/')) {
            return SecurityVerdict::allow($request);
        }

        $identity = $request->identity();

        if ($identity === null || !$identity->hasRole($this->role)) {
            // 403, not 401: we know who you are; you may not do this.
            return SecurityVerdict::deny(403, "Requires role [{$this->role}].");
        }

        // allow($request) keeps the identity the earlier layer resolved.
        return SecurityVerdict::allow($request);
    }
}
