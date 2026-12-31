<?php

declare(strict_types=1);

namespace Examples\SecurityGateway\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\BootFailureException;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;
use Examples\SecurityGateway\{ApiKeyLayer, Provider, RequireRoleLayer};
use Examples\Support\ExampleTestCase;

final class SecurityGatewayTest extends ExampleTestCase
{
    protected function setUp(): void
    {
        parent::setUp();
        Provider::$registrations = 0;
    }

    protected function tearDown(): void
    {
        Provider::$registrations = 0;
        parent::tearDown();
    }

    /** Two tenants, one admin. Layer order: authenticate, then authorise. */
    private function bootWithKeys(array $extraLayers = []): void
    {
        $this->boot(modules: [Provider::class], security: [
            new ApiKeyLayer([
                'key-acme-alice' => Identity::asUser('alice', 'acme', ['user']),
                'key-acme-admin' => Identity::asUser('root', 'acme', ['user', 'admin']),
                'key-globex-bob' => Identity::asUser('bob', 'globex', ['user']),
            ]),
            new RequireRoleLayer('/invoices/admin', 'admin'),
            ...$extraLayers,
        ]);
    }

    public function test_a_request_without_a_key_is_denied_with_the_security_envelope(): void
    {
        $this->bootWithKeys();

        $response = $this->get('/invoices')->assertUnauthorized()->assertErrorCode('security.denied');

        self::assertSame('API key missing.', $response->json()['error']['message']);
    }

    public function test_an_unknown_key_is_denied(): void
    {
        $this->bootWithKeys();

        $response = $this->get('/invoices', ['HTTP_X_API_KEY' => 'guessed'])
            ->assertUnauthorized()
            ->assertErrorCode('security.denied');

        self::assertSame('API key invalid.', $response->json()['error']['message']);
        // Every denial carries the request id, so a support ticket can be traced.
        self::assertNotEmpty($response->json()['error']['requestId']);
    }

    /** The headline benefit: a denial costs zero module loading and zero queries. */
    public function test_a_denied_request_never_loads_the_module(): void
    {
        $this->bootWithKeys();

        $this->get('/invoices')->assertUnauthorized();

        self::assertSame(0, Provider::$registrations, 'register() must not run for a denied request.');
        self::assertSame([], $this->db->statements);
    }

    public function test_the_resolved_identity_reaches_the_controller(): void
    {
        $this->bootWithKeys();

        $this->get('/invoices/whoami', ['HTTP_X_API_KEY' => 'key-acme-alice'])
            ->assertOk()
            ->assertExactJson(['user' => 'alice', 'tenant' => 'acme', 'roles' => ['user']]);

        self::assertSame(1, Provider::$registrations);
    }

    /** Same route, same code: each tenant's query is scoped by its own credential. */
    public function test_the_repository_scopes_every_query_to_the_callers_tenant(): void
    {
        $this->bootWithKeys();

        $this->get('/invoices', ['HTTP_X_API_KEY' => 'key-acme-alice'])->assertOk();
        $this->get('/invoices', ['HTTP_X_API_KEY' => 'key-globex-bob'])->assertOk();

        self::assertSame(
            [['tenant' => 'acme'], ['tenant' => 'globex']],
            array_column($this->db->statements, 'params'),
        );
    }

    /** The role layer sees the identity the API-key layer resolved before it. */
    public function test_a_later_layer_authorises_with_the_identity_an_earlier_layer_resolved(): void
    {
        $this->bootWithKeys();

        $this->get('/invoices/admin/report', ['HTTP_X_API_KEY' => 'key-acme-alice'])
            ->assertForbidden()
            ->assertErrorCode('security.denied');

        $this->get('/invoices/admin/report', ['HTTP_X_API_KEY' => 'key-acme-admin'])
            ->assertOk()
            ->assertJsonFragment(['report' => 'all invoices, all tenants']);
    }

    /** First deny wins: the layers after it are never asked. */
    public function test_the_first_denial_short_circuits_the_remaining_layers(): void
    {
        // $this->security is a counting pass-through layer from the test bench.
        $this->bootWithKeys([$this->security]);

        $this->get('/invoices')->assertUnauthorized();
        self::assertSame(0, $this->security->calls);

        $this->get('/invoices', ['HTTP_X_API_KEY' => 'key-acme-alice'])->assertOk();
        self::assertSame(1, $this->security->calls);
    }

    /** Secure by default: no layer at all is a configuration error, not "allow all". */
    public function test_the_kernel_refuses_to_boot_without_a_security_layer(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessage('No security layers configured.');

        $this->use($this->builder(security: [])->withModules([Provider::class]));
    }
}
