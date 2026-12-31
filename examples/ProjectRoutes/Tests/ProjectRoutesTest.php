<?php

declare(strict_types=1);

namespace Examples\ProjectRoutes\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\BootFailureException;
use Examples\ProjectRoutes\Http\{DashboardController, PingController};
use Examples\ProjectRoutes\Products\Provider as ProductsProvider;
use Examples\ProjectRoutes\Routes;
use Examples\Support\ExampleTestCase;

/**
 * Project routes: thin project endpoints beside the modules, loading only the
 * modules they name, and able to replace a module's page without forking it.
 */
final class ProjectRoutesTest extends ExampleTestCase
{
    protected function setUp(): void
    {
        parent::setUp();

        ProductsProvider::$registrations = 0;
    }

    private function bootProject(): void
    {
        $this->boot(modules: [ProductsProvider::class], routes: Routes::all());
    }

    // ── On-demand loading ────────────────────────────────────────────────────

    /** The module is installed, but a route that does not need it never pays for it. */
    public function test_a_project_route_loads_no_module_by_default(): void
    {
        $this->bootProject();

        $this->get('/ping')->assertOk()->assertExactJson(['pong' => true]);

        self::assertSame(0, ProductsProvider::$registrations);
    }

    public function test_requires_injects_that_modules_contract(): void
    {
        $this->bootProject();

        $this->get('/dashboard')->assertOk()->assertExactJson(['productCount' => 2]);

        self::assertSame(1, ProductsProvider::$registrations);
    }

    /**
     * The same controller on a route WITHOUT requires cannot be built: the
     * contract is simply not there. Dependencies are declared, never ambient.
     */
    public function test_without_requires_the_contract_is_not_available(): void
    {
        $this->boot(modules: [ProductsProvider::class], routes: [
            ['method' => 'GET', 'path' => '/dashboard', 'handler' => DashboardController::class . '@index'],
        ]);

        $this->get('/dashboard')->assertServerError();
        self::assertSame(0, ProductsProvider::$registrations);
    }

    // ── Overriding a module route ────────────────────────────────────────────

    public function test_a_project_route_replaces_the_module_route_on_the_same_method_and_path(): void
    {
        $this->bootProject();

        $this->get('/products')->assertOk()
            ->assertExactJson(['source' => 'project', 'names' => ['Kettle', 'Toaster']]);
    }

    /** Only the overridden key changes; the module's other routes still answer. */
    public function test_the_modules_other_routes_are_untouched(): void
    {
        $this->bootProject();

        $this->get('/products/2')->assertOk()->assertExactJson(['source' => 'module', 'id' => 2]);
    }

    /**
     * The override keeps the module route's NAME, so links the plugin builds
     * with route('products.index') now land on the project's page.
     */
    public function test_the_override_keeps_the_module_routes_name(): void
    {
        $this->bootProject();

        $entry = $this->manifest('route-manifest.php')['GET /products'];

        self::assertSame('products.index', $entry['name']);
        self::assertSame(ProductsProvider::class, $entry['overrides']);
    }

    // ── Mistakes fail the boot, not a request ────────────────────────────────

    public function test_an_unknown_requires_domain_fails_the_boot(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessageMatches('/example\.prodcts/');

        $this->boot(modules: [ProductsProvider::class], routes: [
            ['method' => 'GET', 'path' => '/ping', 'handler' => PingController::class . '@ping',
             'requires' => ['example.prodcts']],
        ]);
    }
}
