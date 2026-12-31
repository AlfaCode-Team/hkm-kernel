<?php

declare(strict_types=1);

namespace Examples\JwtAuth;

use Firebase\JWT\JWT;

/**
 * Mints the tokens JwtLayer accepts. In a real project this sits behind a login
 * endpoint; here the test calls it directly.
 */
final class JwtTokens
{
    /**
     * @param list<string> $roles
     * @param int          $issuedAt unix time; passed in so expiry is testable without sleeping
     */
    public static function issue(
        #[\SensitiveParameter] string $secret,
        string $userId,
        string $tenantId,
        array $roles,
        int $issuedAt,
        int $ttl = 900,
    ): string {
        return JWT::encode([
            'sub'   => $userId,
            'tid'   => $tenantId,
            'roles' => $roles,
            'iat'   => $issuedAt,
            'exp'   => $issuedAt + $ttl,   // short-lived: a leaked token expires on its own
        ], $secret, 'HS256');
    }
}
