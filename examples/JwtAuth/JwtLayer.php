<?php

declare(strict_types=1);

namespace Examples\JwtAuth;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Contracts\SecurityLayerContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\SecurityVerdict;
use Firebase\JWT\{ExpiredException, JWT, Key};

/**
 * Bearer-JWT authentication as a SecurityGateway layer.
 *
 * The kernel ships no JWT layer: how a project issues tokens (claims, issuer,
 * key rotation) is its own business. firebase/php-jwt is already a kernel
 * dependency, so the layer is this one small class.
 *
 * Secure by default: EVERY path needs a token except the listed public prefixes.
 * Forgetting to list a new route makes it private, never accidentally public.
 */
final class JwtLayer implements SecurityLayerContract
{
    /** @param list<string> $publicPrefixes paths that need no token, e.g. ['/account/status'] */
    public function __construct(
        #[\SensitiveParameter] private readonly string $secret,
        private readonly array $publicPrefixes = [],
    ) {}

    public function check(Request $request): SecurityVerdict
    {
        if ($this->isPublic($request->path())) {
            return SecurityVerdict::allow($request);
        }

        $token = $request->bearerToken();

        if ($token === null) {
            return SecurityVerdict::deny(401, 'Bearer token missing.');
        }

        // A layer must never throw, and JWT::decode throws for every bad token.
        try {
            // The Key pins the algorithm: a token whose header says "none" or
            // "RS256" is refused, whatever it claims.
            $claims = JWT::decode($token, new Key($this->secret, 'HS256'));
        } catch (ExpiredException) {
            return SecurityVerdict::deny(401, 'Token expired.');
        } catch (\Throwable) {
            // Bad signature, malformed, wrong alg, not yet valid: the client
            // learns only that the token is no good.
            return SecurityVerdict::deny(401, 'Token invalid.');
        }

        if (!isset($claims->sub, $claims->tid) || !\is_string($claims->sub) || !\is_string($claims->tid)) {
            return SecurityVerdict::deny(401, 'Token invalid.');
        }

        $roles = isset($claims->roles) && \is_array($claims->roles)
            ? array_values(array_filter($claims->roles, 'is_string'))
            : [];

        return SecurityVerdict::allowWithIdentity(
            Identity::asUser($claims->sub, $claims->tid, $roles, tokenType: 'jwt'),
        );
    }

    private function isPublic(string $path): bool
    {
        foreach ($this->publicPrefixes as $prefix) {
            if ($path === $prefix || str_starts_with($path, rtrim($prefix, '/') . '/')) {
                return true;
            }
        }

        return false;
    }
}
