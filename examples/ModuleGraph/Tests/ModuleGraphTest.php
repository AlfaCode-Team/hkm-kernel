<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\BootFailureException;
use Examples\ModuleGraph\Broken;
use Examples\ModuleGraph\Catalog\Provider as Catalog;
use Examples\ModuleGraph\LoadLog;
use Examples\ModuleGraph\Orders\Provider as Orders;
use Examples\ModuleGraph\Reports\Provider as Reports;
use Examples\Support\ExampleTestCase;

final class ModuleGraphTest extends ExampleTestCase
{
    protected function setUp(): void
    {
        parent::setUp();
        LoadLog::reset();
    }

    protected function tearDown(): void
    {
        LoadLog::reset();
        parent::tearDown();
    }

    private function bootShop(): void
    {
        $this->boot(modules: [Catalog::class, Orders::class, Reports::class]);
    }

    public function test_orders_uses_the_contract_catalog_publishes(): void
    {
        $this->bootShop();

        $this->get('/orders/quote/pen')
            ->assertOk()
            ->assertExactJson(['sku' => 'pen', 'quantity' => 3, 'total' => 450, 'loaded' => ['example.catalog', 'example.orders']]);
    }

    /** Load only what is needed: the route's module plus its requires closure, nothing else. */
    public function test_a_request_registers_only_the_route_module_and_what_it_requires(): void
    {
        $this->bootShop();

        $this->get('/orders/quote/notebook')->assertOk();

        self::assertEqualsCanonicalizing(['example.catalog', 'example.orders'], LoadLog::$registered);
        self::assertNotContains('example.reports', LoadLog::$registered);
    }

    public function test_an_unrelated_route_loads_neither_orders_nor_catalog(): void
    {
        $this->bootShop();

        $this->get('/reports')->assertOk();

        self::assertSame(['example.reports'], LoadLog::$registered);
    }

    /** Fresh container per request: register() runs again for every request. */
    public function test_modules_are_registered_again_for_every_request(): void
    {
        $this->bootShop();

        $this->get('/reports')->assertOk();
        $this->get('/reports')->assertOk();

        self::assertSame(['example.reports', 'example.reports'], LoadLog::$registered);
    }

    /** Isolation: an internal binding is unreachable from another module's scope. */
    public function test_an_internal_binding_cannot_be_reached_from_another_scope(): void
    {
        $this->bootShop();

        $response = $this->get('/orders/peek');

        $response->assertServerError()->assertDontSee('notebook');
        self::assertArrayNotHasKey('leaked', $response->json());
    }

    /** With APP_DEBUG on, the JSON error names the reason: a scope violation. */
    public function test_the_scope_violation_is_named_when_debugging(): void
    {
        $this->setEnv('APP_DEBUG', 'true');
        $this->bootShop();

        $this->get('/orders/peek', ['HTTP_ACCEPT' => 'application/json'])
            ->assertServerError()
            ->assertSee('Cannot resolve internal')
            ->assertSee('example.catalog');
    }

    // ── The graph is checked at BUILD time, not on the first unlucky request ──

    public function test_two_modules_solving_the_same_domain_fail_the_boot(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessageMatches('/Module conflict detected.*example\.catalog/s');

        $this->boot(modules: [Catalog::class, Broken\DuplicateCatalog\Provider::class]);
    }

    public function test_a_requires_cycle_fails_the_boot(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessageMatches('/Circular dependency detected: example\.cycle\.a -> example\.cycle\.b -> example\.cycle\.a/');

        $this->boot(modules: [Broken\CycleA\Provider::class, Broken\CycleB\Provider::class]);
    }

    public function test_requiring_an_unknown_domain_fails_the_boot(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessageMatches('/example\.nowhere/');

        $this->boot(modules: [Catalog::class, Broken\Dangling\Provider::class]);
    }

    /** Leaving a required module out of withModules() is the same failure, caught the same way. */
    public function test_forgetting_a_required_module_fails_the_boot(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessageMatches('/requires \'example\.catalog\'/');

        $this->boot(modules: [Orders::class]);
    }
}
