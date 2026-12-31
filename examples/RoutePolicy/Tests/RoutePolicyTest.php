<?php

declare(strict_types=1);

namespace Examples\RoutePolicy\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\BootFailureException;
use Examples\RoutePolicy\Http\HealthController;
use Examples\RoutePolicy\Mail\Provider as MailProvider;
use Examples\RoutePolicy\Reports\Provider as ReportsProvider;
use Examples\Support\ExampleTestCase;

/**
 * Route policy: the project decides which plugin routes are exposed, without
 * forking the plugin. Both verbs are applied at boot, so a hidden route costs
 * nothing at request time and simply 404s.
 */
final class RoutePolicyTest extends ExampleTestCase
{
    private const PLUGINS = [MailProvider::class, ReportsProvider::class];

    /** Every route this example's plugins publish, and the status each gives when exposed. */
    private const SURFACE = [
        'GET /mail/status'       => 200,
        'POST /mail/send'        => 202,
        'GET /mail/demo'         => 200,
        'GET /mail/demo/send'    => 200,
        'GET /mail/demo/preview' => 200,
        'GET /reports'           => 200,
        'GET /reports/export'    => 200,
    ];

    /** @return array<string, int> "METHOD /path" => status, for every plugin route */
    private function surface(): array
    {
        $seen = [];
        foreach (array_keys(self::SURFACE) as $route) {
            [$method, $path] = explode(' ', $route, 2);
            $seen[$route] = $this->call($method, $path)->status();
        }

        return $seen;
    }

    /** @param list<string> $exposed the routes expected to answer; all others 404 */
    private function assertExposed(array $exposed): void
    {
        $expected = [];
        foreach (self::SURFACE as $route => $status) {
            $expected[$route] = in_array($route, $exposed, true) ? $status : 404;
        }

        self::assertSame($expected, $this->surface());
    }

    public function test_without_a_policy_every_plugin_route_is_exposed(): void
    {
        $this->boot(modules: self::PLUGINS);

        $this->assertExposed(array_keys(self::SURFACE));
    }

    // ── disable: subtract ────────────────────────────────────────────────────

    public function test_one_route_is_disabled_by_method_and_path(): void
    {
        $this->boot(modules: self::PLUGINS, disable: ['GET /mail/demo/send']);

        $this->assertExposed(['GET /mail/status', 'POST /mail/send', 'GET /mail/demo', 'GET /mail/demo/preview',
            'GET /reports', 'GET /reports/export']);
    }

    /**
     * A trailing `*` disables a whole subtree, the stem included. It keeps
     * covering demo routes a future plugin version adds; a list of exact paths
     * would silently let them through.
     */
    public function test_a_prefix_disables_a_whole_subtree(): void
    {
        $this->boot(modules: self::PLUGINS, disable: ['GET /mail/demo/*']);

        $this->assertExposed(['GET /mail/status', 'POST /mail/send', 'GET /reports', 'GET /reports/export']);
    }

    /** "GET /mail/*" hides pages; it does not quietly remove the POST that sends. */
    public function test_a_prefix_is_method_specific(): void
    {
        $this->boot(modules: self::PLUGINS, disable: ['GET /mail/*']);

        $this->assertExposed(['POST /mail/send', 'GET /reports', 'GET /reports/export']);
    }

    /** A bare module domain switches off every route that module publishes. */
    public function test_a_module_domain_disables_all_of_its_routes(): void
    {
        $this->boot(modules: self::PLUGINS, disable: ['example.reports']);

        $this->assertExposed(['GET /mail/status', 'POST /mail/send', 'GET /mail/demo', 'GET /mail/demo/send',
            'GET /mail/demo/preview']);
    }

    /** A disable spec that matches nothing is a typo, and the boot says so. */
    public function test_a_disable_spec_that_matches_nothing_fails_the_boot(): void
    {
        $this->expectException(BootFailureException::class);

        $this->boot(modules: self::PLUGINS, disable: ['GET /mail/dmeo/*']);
    }

    // ── allow: expose only what is named ─────────────────────────────────────

    /**
     * The safer default when a plugin install can add routes nobody reviewed:
     * name what you want, and everything else is dropped, including routes a
     * plugin upgrade adds later.
     */
    public function test_an_allow_list_exposes_only_what_it_names(): void
    {
        $this->use($this->builder()
            ->withModules(self::PLUGINS)
            ->withRouteAllowPolicy(['GET /mail/status', 'example.reports']));

        $this->assertExposed(['GET /mail/status', 'GET /reports', 'GET /reports/export']);
    }

    /** Allow a whole module, then subtract the parts you do not want. */
    public function test_allow_and_disable_compose(): void
    {
        $this->use($this->builder()
            ->withModules(self::PLUGINS)
            ->withRouteAllowPolicy(['example.mail'])
            ->withRoutePolicy(['GET /mail/demo/*']));

        $this->assertExposed(['GET /mail/status', 'POST /mail/send']);
    }

    /**
     * Unlike disable, an allow spec may name a plugin this deployment has not
     * installed: shared base configuration stays valid everywhere.
     */
    public function test_an_allow_spec_that_matches_nothing_does_not_fail(): void
    {
        $this->use($this->builder()
            ->withModules(self::PLUGINS)
            ->withRouteAllowPolicy(['GET /mail/status', 'example.not-installed']));

        $this->assertExposed(['GET /mail/status']);
    }

    /** Policies govern PLUGIN routes. The project's own routes are never filtered. */
    public function test_project_routes_are_never_filtered(): void
    {
        $this->use($this->builder()
            ->withModules(self::PLUGINS)
            ->withRouteAllowPolicy(['GET /mail/status'])
            ->withRoutes([['method' => 'GET', 'path' => '/health', 'handler' => HealthController::class . '@health']]));

        $this->get('/health')->assertOk()->assertExactJson(['healthy' => true]);
        $this->get('/reports')->assertNotFound();
    }
}
