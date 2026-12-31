<?php

declare(strict_types=1);

namespace Examples\HooksAndFilters\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\BootFailureException;
use Examples\HooksAndFilters\Reports\Provider as Reports;
use Examples\HooksAndFilters\Reports\ReportsController;
use Examples\HooksAndFilters\Shop\Provider as Shop;
use Examples\Support\ExampleTestCase;

final class HooksAndFiltersTest extends ExampleTestCase
{
    public function test_hooks_and_filters_run_in_pipeline_order(): void
    {
        $this->boot(modules: [Shop::class, Reports::class]);

        $this->get('/shop/trace')->assertOk()->assertExactJson([
            'trace' => [
                'after.security',
                'after.load (container ready)',
                'filter:stamp',            // route filters sit between after.load and after.execute
                'after.execute:10',        // priority 10 before 20, though registered second
                'after.execute:20',
            ],
            'filters' => ['stamp'],
        ]);
    }

    public function test_after_execute_hooks_see_the_controllers_response(): void
    {
        $this->boot(modules: [Shop::class]);

        $this->get('/shop/trace')
            ->assertHeader('X-Controller-Status', '200')
            ->assertHeader('X-Stamp', 'shop');
    }

    /** after.security runs before routing, so it sees even a request that matches nothing. */
    public function test_an_after_security_hook_sees_unmatched_requests_too(): void
    {
        $this->boot(modules: [Shop::class]);

        $this->get('/no/such/page')->assertNotFound()->assertHeader('X-Gate', 'seen');
    }

    /** Hooks are global; routeFilters only cover the module that declares them. */
    public function test_hooks_reach_other_modules_but_module_wide_filters_do_not(): void
    {
        $this->boot(modules: [Shop::class, Reports::class]);

        $response = $this->get('/reports/daily')->assertOk()->assertHeaderMissing('X-Stamp');

        self::assertSame(['throttle'], $response->json()['filters']);
        self::assertContains('after.security', $response->json()['trace']);
    }

    public function test_route_filter_arguments_come_from_the_route(): void
    {
        $this->boot(modules: [Shop::class, Reports::class]);

        // /shop/limited declares throttle:3,1 ...
        foreach (['2', '1', '0'] as $remaining) {
            $this->get('/shop/limited')->assertOk()->assertHeader('X-RateLimit-Remaining', $remaining);
        }
        $this->get('/shop/limited')->assertStatus(429);

        // ... /reports/daily declares throttle:2,1: same filter, its own limit.
        $this->get('/reports/daily')->assertOk();
        $this->get('/reports/daily')->assertOk();
        $this->get('/reports/daily')->assertStatus(429);
    }

    /** A refusing filter short-circuits: the controller and inner stages never run. */
    public function test_a_refused_request_never_reaches_the_controller(): void
    {
        $this->boot(modules: [Shop::class]);

        foreach ([1, 2, 3] as $_) {
            $this->get('/shop/limited');
        }

        $this->get('/shop/limited')->assertStatus(429)->assertHeaderMissing('X-Controller-Status');
    }

    /** requiresFilters: forgetting the module that provides an alias fails the BOOT. */
    public function test_a_module_requiring_an_unprovided_filter_cannot_boot(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessageMatches('/requiresFilters \[throttle\]/');

        $this->boot(modules: [Reports::class]);
    }

    /** Strict filters: a route naming an alias nobody registered fails before serving anything. */
    public function test_an_unregistered_filter_alias_is_refused(): void
    {
        $this->boot(modules: [Shop::class], routes: [[
            'method' => 'GET', 'path' => '/typo', 'handler' => ReportsController::class . '@daily',
            'filters' => ['throtle:5,1'],
        ]]);

        try {
            $this->get('/shop/trace');
            self::fail('The pipeline must refuse to build with an unknown filter alias.');
        } catch (\InvalidArgumentException $e) {
            self::assertStringContainsString('declares filter [throtle]', $e->getMessage());
            self::assertStringContainsString('Registered aliases: stamp, throttle', $e->getMessage());
        }
    }
}
