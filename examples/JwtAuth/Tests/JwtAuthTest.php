<?php

declare(strict_types=1);

namespace Examples\JwtAuth\Tests;

use Examples\JwtAuth\{JwtLayer, JwtTokens, Provider};
use Examples\Support\ExampleTestCase;
use Firebase\JWT\JWT;

final class JwtAuthTest extends ExampleTestCase
{
    /** HS256 keys must be at least 32 bytes; php-jwt refuses shorter ones. */
    private const SECRET = 'example-jwt-secret-0123456789abcdef';

    /** A fixed "now", so expiry is decided by the test, not the wall clock. */
    private const NOW = 1767225600; // 2026-01-01 00:00:00 UTC

    private ?int $previousTimestamp;

    protected function setUp(): void
    {
        parent::setUp();

        // JWT::$timestamp is php-jwt's global "now". Pin it, and put it back.
        $this->previousTimestamp = JWT::$timestamp;
        JWT::$timestamp = self::NOW;

        $this->boot(modules: [Provider::class], security: [
            new JwtLayer(self::SECRET, publicPrefixes: ['/account/status']),
        ]);
    }

    protected function tearDown(): void
    {
        JWT::$timestamp = $this->previousTimestamp;
        parent::tearDown();
    }

    /** @param list<string> $roles */
    private function token(array $roles = ['user'], int $issuedAt = self::NOW, string $secret = self::SECRET): string
    {
        return JwtTokens::issue($secret, 'user-7', 'acme', $roles, $issuedAt);
    }

    /** @return array<string, string> */
    private function bearer(string $token): array
    {
        return ['HTTP_AUTHORIZATION' => 'Bearer ' . $token];
    }

    private function assertDenied(string $token, string $message): void
    {
        $response = $this->get('/account/me', $this->bearer($token))
            ->assertUnauthorized()
            ->assertErrorCode('security.denied');

        self::assertSame($message, $response->json()['error']['message']);
    }

    public function test_a_public_route_needs_no_token(): void
    {
        $this->get('/account/status')->assertOk()->assertExactJson(['status' => 'up']);
    }

    public function test_a_protected_route_without_a_token_is_401(): void
    {
        $response = $this->get('/account/me')->assertUnauthorized()->assertErrorCode('security.denied');

        self::assertSame('Bearer token missing.', $response->json()['error']['message']);
    }

    public function test_a_valid_token_becomes_the_identity_the_controller_sees(): void
    {
        $this->get('/account/me', $this->bearer($this->token()))
            ->assertOk()
            ->assertExactJson(['user' => 'user-7', 'tenant' => 'acme', 'roles' => ['user']]);
    }

    public function test_an_expired_token_is_401(): void
    {
        // Issued two hours ago with a 15-minute lifetime.
        $this->assertDenied($this->token(issuedAt: self::NOW - 7200), 'Token expired.');
    }

    public function test_a_token_signed_with_another_key_is_401(): void
    {
        $this->assertDenied($this->token(secret: 'someone-elses-secret-0123456789abcdef'), 'Token invalid.');
    }

    /** Editing the payload (here: granting yourself admin) breaks the signature. */
    public function test_a_tampered_token_is_401(): void
    {
        [$header, , $signature] = explode('.', $this->token());
        $forged = rtrim(strtr(base64_encode((string) json_encode([
            'sub' => 'user-7', 'tid' => 'acme', 'roles' => ['admin'], 'iat' => self::NOW, 'exp' => self::NOW + 900,
        ])), '+/', '-_'), '=');

        $this->assertDenied("{$header}.{$forged}.{$signature}", 'Token invalid.');
    }

    /** The classic JWT attack: an unsigned token that declares alg "none". */
    public function test_an_unsigned_alg_none_token_is_401(): void
    {
        $b64 = static fn(array $part): string => rtrim(strtr(base64_encode((string) json_encode($part)), '+/', '-_'), '=');
        $unsigned = $b64(['typ' => 'JWT', 'alg' => 'none']) . '.'
            . $b64(['sub' => 'user-7', 'tid' => 'acme', 'roles' => ['admin'], 'exp' => self::NOW + 900]) . '.';

        $this->assertDenied($unsigned, 'Token invalid.');
    }

    public function test_garbage_is_401_not_a_crash(): void
    {
        $this->assertDenied('not-a-jwt', 'Token invalid.');
    }

    public function test_roles_from_the_token_are_checked_by_the_action(): void
    {
        $this->get('/account/stats', $this->bearer($this->token(['user'])))
            ->assertForbidden()
            ->assertErrorCode('auth.forbidden');

        $this->get('/account/stats', $this->bearer($this->token(['user', 'admin'])))
            ->assertOk()
            ->assertExactJson(['users' => 42]);
    }
}
