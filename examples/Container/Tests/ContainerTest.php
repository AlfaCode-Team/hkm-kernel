<?php

declare(strict_types=1);

namespace Examples\Container\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\{CoreContainer, ModuleContainer};
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;
use Examples\Container\Discounts\Provider as Discounts;
use Examples\Container\ExchangeRates;
use Examples\Container\Shop\Provider as Shop;
use Examples\Support\ExampleTestCase;

final class ContainerTest extends ExampleTestCase
{
    /** How many times the ExchangeRates factory ran. */
    private int $ratesBuilt = 0;

    /** Shop + Discounts, with ExchangeRates bound as a LAZY core service. */
    private function bootShop(): void
    {
        $this->use(
            $this->builder()
                ->withModules([Shop::class, Discounts::class])
                ->withPorts([
                    // A Closure is a lazy singleton factory: nothing is built
                    // until the first request that needs it, then never again.
                    ExchangeRates::class => function (): ExchangeRates {
                        $this->ratesBuilt++;

                        return new ExchangeRates(['EUR' => 90]);
                    },
                ]),
        );
    }

    public function test_a_closure_port_is_built_lazily_and_only_once(): void
    {
        $this->bootShop();
        self::assertSame(0, $this->ratesBuilt, 'build() must not construct it');

        $this->get('/shop/whoami')->assertOk();
        self::assertSame(0, $this->ratesBuilt, 'a request that does not use it must not construct it');

        $this->get('/shop/quote/1000')->assertOk()->assertJsonFragment(['eur' => 900]);
        $this->get('/shop/quote/2000')->assertOk()->assertJsonFragment(['eur' => 1800]);
        self::assertSame(1, $this->ratesBuilt, 'shared for the life of the process');
    }

    public function test_the_core_container_is_frozen_once_the_kernel_serves(): void
    {
        $this->bootShop();
        $this->get('/shop/whoami')->assertOk();

        $core = $this->kernel->container();
        self::assertTrue($core->isFrozen());

        // A request handler cannot sneak app-wide state into the shared container.
        $this->expectException(\LogicException::class);
        $core->singleton('late.binding', static fn() => new \stdClass());
    }

    /** singleton() in a ModuleContainer = shared within ONE request, fresh for the next. */
    public function test_request_scoped_state_never_leaks_between_requests(): void
    {
        $this->bootShop();

        foreach ([1, 2, 3] as $_) {
            // Controller and Cart each hit the tally once: always 2, never 4 or 6.
            $this->get('/shop/quote/100')->assertOk()->assertJsonFragment(['tally' => 2]);
        }
    }

    public function test_the_identity_is_available_in_the_module_container(): void
    {
        $this->bootShop();
        $nurse = new Identity(userId: 'u-42', tenantId: 't-1', roles: ['nurse'], permissions: [], tokenType: 'jwt');

        $this->actingAs($nurse, 'GET', '/shop/whoami')->assertExactJson(['user' => 'u-42', 'guest' => false]);

        // The next request starts clean: no identity carried over.
        $this->get('/shop/whoami')->assertExactJson(['user' => '', 'guest' => true]);
    }

    public function test_an_optional_dependency_is_null_when_its_module_is_not_loaded(): void
    {
        $this->bootShop();

        $this->get('/shop/quote/1000')->assertOk()->assertExactJson([
            'usd' => 1000, 'eur' => 900, 'discount' => null, 'tally' => 2,
        ]);
    }

    public function test_a_route_can_pull_the_optional_module_into_its_graph(): void
    {
        $this->bootShop();

        $this->get('/shop/discounted/1000')->assertOk()->assertExactJson([
            'usd' => 900, 'eur' => 810, 'discount' => 'ten-percent-off', 'tally' => 2,
        ]);
    }

    /** No global container: it would be shared across coroutines under OpenSwoole. */
    public function test_neither_container_can_be_used_as_a_global_singleton(): void
    {
        foreach ([static fn() => ModuleContainer::getInstance(), static fn() => CoreContainer::getInstance()] as $grab) {
            try {
                $grab();
                self::fail('getInstance() must be disabled');
            } catch (\LogicException $e) {
                self::assertStringContainsString('getInstance() is disabled', $e->getMessage());
            }
        }
    }
}
