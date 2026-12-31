<?php

declare(strict_types=1);

namespace Examples\Config\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\BootFailureException;
use Examples\Config\Billing\Provider;
use Examples\Support\ExampleTestCase;

/**
 * Module defaults + project overrides, compiled once at boot, read by dotted
 * key; and env vars a module needs checked BEFORE the first request.
 */
final class ConfigTest extends ExampleTestCase
{
    protected function setUp(): void
    {
        parent::setUp();

        $this->setEnv('BILLING_API_KEY', 'sk_test_123');
        $this->setEnv('BILLING_TIMEOUT', '15');
    }

    public function test_module_defaults_are_readable_by_dotted_key(): void
    {
        $config = $this->boot(modules: [Provider::class])->config();

        self::assertSame('EUR', $config->get('billing.currency'));
        self::assertSame(3, $config->get('billing.retry.times'));
        self::assertSame(15, $config->get('billing.timeout'), 'read from env at compile time');
        self::assertSame('eu-west', $config->get('billing.region'), 'optional var unset: the file default');
        self::assertSame('fallback', $config->get('billing.nope', 'fallback'));
        self::assertTrue($config->has('billing.retry'));
        self::assertArrayHasKey('gateways', $config->group('billing'));
    }

    /**
     * The project's config/billing.php names only what it changes. Maps merge
     * key by key; a LIST is replaced whole — appending would leave no way to
     * remove a default gateway.
     */
    public function test_project_config_wins_and_lists_are_replaced(): void
    {
        $this->projectConfig('billing', <<<'PHP'
            <?php return [
                'currency' => 'USD',
                'retry'    => ['times' => 5],
                'gateways' => ['adyen'],
            ];
            PHP);

        $config = $this->boot(modules: [Provider::class])->config();

        self::assertSame('USD', $config->get('billing.currency'), 'project wins');
        self::assertSame(5, $config->get('billing.retry.times'), 'project wins inside a map');
        self::assertSame(100, $config->get('billing.retry.sleep_ms'), 'siblings it did not name are kept');
        self::assertSame(['adyen'], $config->get('billing.gateways'), 'a list is replaced, not appended');
    }

    public function test_a_project_can_add_its_own_groups(): void
    {
        $this->projectConfig('app', "<?php return ['name' => 'Clinic'];");

        self::assertSame('Clinic', $this->boot(modules: [Provider::class])->config()->get('app.name'));
    }

    public function test_a_controller_receives_the_repository_by_type_hint(): void
    {
        $this->projectConfig('billing', "<?php return ['currency' => 'GBP'];");
        $this->setEnv('BILLING_REGION', 'us-east');

        $this->boot(modules: [Provider::class]);

        $this->get('/billing/settings')->assertOk()->assertExactJson([
            'currency' => 'GBP',
            'retries'  => 3,
            'gateways' => ['stripe', 'paypal'],
            'timeout'  => 15,
            'region'   => 'us-east',
        ]);
    }

    // ── module.json config[]: validated at boot ──────────────────────────────

    /**
     * Every problem in ONE failure — a missing var and a mistyped one — so a
     * deploy is fixed in one pass, not one restart per variable. And it fails
     * at boot, not on the first request that happens to read the value.
     */
    public function test_boot_fails_listing_every_missing_or_mistyped_var(): void
    {
        $this->setEnv('BILLING_API_KEY', '');      // empty counts as missing
        $this->setEnv('BILLING_TIMEOUT', 'soon');  // declared "type": "int"

        try {
            $this->boot(modules: [Provider::class]);
            self::fail('boot should have refused the configuration');
        } catch (BootFailureException $e) {
            $message = $e->getMessage();
            self::assertStringContainsString('Missing: BILLING_API_KEY (required by billing)', $message);
            self::assertStringContainsString('Invalid: BILLING_TIMEOUT must be int (declared by billing)', $message);
            self::assertStringNotContainsString('BILLING_REGION', $message, '"required": false may be absent');
        }
    }

    public function test_a_typed_var_with_a_valid_value_boots(): void
    {
        $this->setEnv('BILLING_TIMEOUT', '45');

        self::assertSame(45, $this->boot(modules: [Provider::class])->config()->get('billing.timeout'));
    }

    /** Write $root/config/<group>.php — the project's config dir — before boot. */
    private function projectConfig(string $group, string $php): void
    {
        if (!is_dir($this->path('config'))) {
            mkdir($this->path('config'), 0775, true);
        }
        file_put_contents($this->path('config/' . $group . '.php'), $php);
    }
}
