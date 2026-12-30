<?php

declare(strict_types=1);

namespace Examples\RouteGroups\Tests;

use Examples\RouteGroups\Audit\Provider as AuditProvider;
use Examples\RouteGroups\Inventory\Provider as InventoryProvider;
use Examples\RouteGroups\Routes;
use Examples\Support\ExampleTestCase;

/**
 * Route groups: shared prefix, name, filters, requires and host, declared once.
 */
final class RouteGroupsTest extends ExampleTestCase
{
    protected function setUp(): void
    {
        parent::setUp();

        $this->boot(
            modules: [InventoryProvider::class, AuditProvider::class],
            groups: Routes::groups(),
        );
    }

    // ── Prefix, name, filters ────────────────────────────────────────────────

    public function test_nested_prefixes_concatenate(): void
    {
        $this->get('/api/v1/ping')->assertOk()->assertExactJson(['pong' => true]);
        $this->get('/ping')->assertNotFound();
    }

    public function test_nested_names_concatenate(): void
    {
        self::assertSame('api.v1.ping', $this->manifest('route-manifest.php')['GET /api/v1/ping']['name']);
        self::assertArrayHasKey('api.v1.ping', $this->manifest('route-names.php'));
    }

    /** The outer group's filter runs first, then the inner group's. */
    public function test_nested_filters_are_merged_outer_first(): void
    {
        self::assertSame(['audit', 'staff'], $this->manifest('route-manifest.php')['GET /api/v1/ping']['filters']);

        $this->get('/api/v1/ping')->assertOk()->assertHeader('X-Filters', 'audit,staff');
    }

    // ── requires ─────────────────────────────────────────────────────────────

    /** Both routes in the group receive the inventory contract. */
    public function test_a_group_requires_reaches_every_route_inside_it(): void
    {
        $this->get('/stock/apple')->assertOk()->assertExactJson(['sku' => 'apple', 'count' => 12]);
        $this->get('/stock/pear/in-stock')->assertOk()->assertExactJson(['sku' => 'pear', 'inStock' => false]);

        self::assertSame(['example.inventory'], $this->manifest('route-manifest.php')['GET /stock/{sku:alpha}']['requires']);
    }

    // ── Hosts ────────────────────────────────────────────────────────────────

    public function test_an_exact_domain_answers_on_that_host(): void
    {
        $this->get('/', ['HTTP_HOST' => 'shop.example.test'])->assertExactJson(['site' => 'exact']);
    }

    public function test_a_wildcard_domain_answers_on_any_subdomain_of_its_parent(): void
    {
        $this->get('/', ['HTTP_HOST' => 'news.example.test'])->assertExactJson(['site' => 'wildcard']);
    }

    /** A bare `subdomain` answers on that first label of ANY domain. */
    public function test_a_subdomain_group_answers_on_that_label_everywhere(): void
    {
        $this->get('/', ['HTTP_HOST' => 'shop.another-brand.test'])->assertExactJson(['site' => 'subdomain']);
    }

    /** A host no group names falls back to the ungrouped route. */
    public function test_an_ungrouped_route_answers_on_every_other_host(): void
    {
        $this->get('/', ['HTTP_HOST' => 'localhost'])->assertExactJson(['site' => 'shared']);
        $this->get('/', ['HTTP_HOST' => 'example.test'])->assertExactJson(['site' => 'shared']);
    }

    /**
     * shop.example.test fits all three groups. The most specific wins, whatever
     * the declaration order: exact host > wildcard > bare subdomain.
     */
    public function test_precedence_is_exact_then_wildcard_then_subdomain(): void
    {
        $winners = [];
        foreach (['shop.example.test', 'shop.other.test', 'blog.example.test'] as $host) {
            $winners[$host] = $this->get('/', ['HTTP_HOST' => $host])->json()['site'] ?? null;
        }

        self::assertSame([
            'shop.example.test' => 'exact',     // matches exact, wildcard and subdomain
            'shop.other.test'   => 'subdomain', // only the bare label fits
            'blog.example.test' => 'wildcard',  // only the wildcard fits
        ], $winners);
    }

    /** A port and upper case in the Host header do not change the match. */
    public function test_the_host_is_matched_without_port_or_case(): void
    {
        $this->get('/', ['HTTP_HOST' => 'SHOP.Example.Test:8443'])->assertExactJson(['site' => 'exact']);
    }
}
