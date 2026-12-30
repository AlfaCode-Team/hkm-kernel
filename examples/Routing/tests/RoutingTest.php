<?php

declare(strict_types=1);

namespace Examples\Routing\Tests;

use Examples\Routing\Provider;
use Examples\Support\ExampleTestCase;

/**
 * Routing: the shape of a URL is checked by the router, before any module code
 * runs. Every rule here is compiled from module.json at boot.
 */
final class RoutingTest extends ExampleTestCase
{
    // ── Typed parameters ─────────────────────────────────────────────────────

    /** routePrefix "/catalog" is put in front of every path in module.json. */
    public function test_the_module_route_prefix_is_applied(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog')->assertOk()->assertExactJson(['route' => 'index']);
    }

    public function test_num_accepts_digits_only(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/products/42')->assertOk()->assertJsonFragment(['id' => '42']);
        $this->get('/catalog/products/abc')->assertNotFound();
    }

    public function test_alpha_accepts_letters_only(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/brands/Acme')->assertOk()->assertJsonFragment(['name' => 'Acme']);
        $this->get('/catalog/brands/acme2')->assertNotFound();
    }

    public function test_slug_accepts_letters_digits_dash_and_underscore(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/articles/hello-world_2026')->assertOk()
            ->assertJsonFragment(['slug' => 'hello-world_2026']);
        $this->get('/catalog/articles/hello.world')->assertNotFound();
    }

    public function test_uuid_accepts_a_uuid_only(): void
    {
        $this->boot(modules: [Provider::class]);

        $uuid = '123e4567-e89b-12d3-a456-426614174000';
        $this->get('/catalog/orders/' . $uuid)->assertOk()->assertJsonFragment(['id' => $uuid]);
        $this->get('/catalog/orders/12345')->assertNotFound();
    }

    public function test_enum_accepts_its_listed_values_only(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/sorted/asc')->assertOk()->assertJsonFragment(['dir' => 'asc']);
        $this->get('/catalog/sorted/desc')->assertOk()->assertJsonFragment(['dir' => 'desc']);
        $this->get('/catalog/sorted/random')->assertNotFound();
    }

    /** `{year:num?}`: one route answers with and without the segment. */
    public function test_an_optional_parameter_may_be_left_out(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/archive')->assertOk()->assertJsonFragment(['year' => 'all']);
        $this->get('/catalog/archive/2026')->assertOk()->assertJsonFragment(['year' => '2026']);
        $this->get('/catalog/archive/last-year')->assertNotFound(); // still typed
    }

    /** `{file:path}` crosses '/', which a plain `{file}` would not. */
    public function test_a_path_parameter_spans_several_segments(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/files/manuals/2026/setup.pdf')->assertOk()
            ->assertJsonFragment(['file' => 'manuals/2026/setup.pdf']);
    }

    /**
     * The benefit of `path` over `any`: a '..' never reaches the controller, not
     * even percent-encoded, because the router decodes the value and checks it
     * again. A file-serving action cannot be walked out of its folder.
     */
    public function test_a_path_parameter_refuses_traversal(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/files/../../etc/passwd')->assertNotFound();
        $this->get('/catalog/files/..%2F..%2Fetc%2Fpasswd')->assertNotFound();
    }

    // ── Matching order ───────────────────────────────────────────────────────

    /**
     * module.json declares `/items/{id}` BEFORE `/items/latest`, yet the static
     * route wins. Order of declaration never decides a match.
     */
    public function test_a_static_route_beats_a_dynamic_one(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/items/latest')->assertOk()->assertExactJson(['route' => 'latest']);
        $this->get('/catalog/items/7')->assertOk()->assertExactJson(['route' => 'item', 'id' => '7']);
    }

    // ── HEAD and wrong methods ───────────────────────────────────────────────

    /** No HEAD route is declared: the GET route serves it, minus the body. */
    public function test_head_is_served_by_the_get_route_without_a_body(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->call('HEAD', '/catalog/products/42')->assertOk()->assertEmptyBody();
    }

    /** By default a wrong method is a plain 404: it does not confirm the path exists. */
    public function test_a_wrong_method_is_a_404_by_default(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->delete('/catalog')->assertNotFound();
    }

    /** Opt in, and the same request is a 405 with the Allow header HTTP asks for. */
    public function test_a_wrong_method_can_be_a_405_with_an_allow_header(): void
    {
        $this->setEnv('ROUTE_METHOD_NOT_ALLOWED', 'true');
        $this->boot(modules: [Provider::class]);

        $response = $this->delete('/catalog')->assertStatus(405)->assertErrorCode('method_not_allowed');

        $allowed = array_map('trim', explode(',', (string) $response->header('Allow')));
        sort($allowed);
        self::assertSame(['GET', 'HEAD', 'POST'], $allowed);
    }

    // ── Trailing slash ───────────────────────────────────────────────────────

    /** strict (the default): '/catalog/' is a different URL from '/catalog'. */
    public function test_a_trailing_slash_is_strict_by_default(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/')->assertNotFound();
    }

    public function test_a_trailing_slash_can_be_ignored(): void
    {
        $this->setEnv('ROUTE_TRAILING_SLASH', 'ignore');
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/')->assertOk()->assertExactJson(['route' => 'index']);
    }

    /** redirect: one canonical URL, so caches and search engines see one page. */
    public function test_a_trailing_slash_can_redirect_to_the_canonical_url(): void
    {
        $this->setEnv('ROUTE_TRAILING_SLASH', 'redirect');
        $this->boot(modules: [Provider::class]);

        $this->get('/catalog/')->assertStatus(301)->assertHeader('Location', '/catalog');
    }
}
