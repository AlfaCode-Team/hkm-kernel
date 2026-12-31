<?php

declare(strict_types=1);

namespace Examples\Waf\Tests;

use AlfacodeTeam\Ground\Fakes\{FakeLogger, FrozenClock};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\LoggerPort;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Layers\WafLayer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Waf\WafMode;
use Examples\Support\ExampleTestCase;
use Examples\Waf\{InternalHeaderRule, Provider};

final class WafTest extends ExampleTestCase
{
    private FakeLogger $logger;

    protected function setUp(): void
    {
        parent::setUp();
        $this->logger = new FakeLogger();
        $this->db->answer('FROM products', [['id' => 1, 'name' => 'Desk lamp']]);
    }

    /**
     * The layer is never handed the logger or the cache: WafLayer is
     * port-aware, and the kernel gives it the ports bound with withPorts().
     */
    private function bootWith(WafLayer $waf): void
    {
        $this->boot(
            modules: [Provider::class],
            ports: [LoggerPort::class => $this->logger],
            security: [$waf],
        );
    }

    private function sqlInjection(): string
    {
        return '/shop/products?q=' . rawurlencode("lamp' UNION SELECT password FROM users--");
    }

    public function test_a_clean_request_reaches_the_controller(): void
    {
        $this->bootWith(new WafLayer());

        $this->get('/shop/products?q=lamp')->assertOk()->assertJsonFragment(['products' => [['id' => 1, 'name' => 'Desk lamp']]]);
        self::assertCount(1, $this->db->statements);
    }

    public function test_sql_injection_is_blocked_before_any_query_runs(): void
    {
        $this->bootWith(new WafLayer());

        $response = $this->get($this->sqlInjection())->assertForbidden()->assertErrorCode('security.denied');

        self::assertSame([], $this->db->statements, 'A WAF denial must never reach the database.');
        // The client is told nothing useful; the log says which rule fired.
        self::assertSame('Request blocked.', $response->json()['error']['message']);
        self::assertSame('injection', $this->logger->at('warning')[0]['context']['rule']);
    }

    public function test_path_traversal_is_blocked(): void
    {
        $this->bootWith(new WafLayer());

        $this->get('/shop/products?q=' . rawurlencode('../../../etc/passwd'))->assertForbidden();
        $this->get('/shop/%2e%2e/%2e%2e/etc/passwd')->assertForbidden();

        self::assertSame([], $this->db->statements);
    }

    /** Scanners probe for well-known files; they are turned away without a 404 page render. */
    public function test_scanner_probes_are_blocked(): void
    {
        $this->bootWith(new WafLayer());

        $this->get('/.env')->assertForbidden();
        $this->get('/wp-login.php')->assertForbidden();
        $this->get('/.git/config')->assertForbidden();
    }

    /** Roll a rule set out safely: Monitor logs what it WOULD block and lets it through. */
    public function test_monitor_mode_logs_but_lets_the_request_through(): void
    {
        $this->bootWith(new WafLayer(mode: WafMode::Monitor));

        $this->get($this->sqlInjection())->assertOk();

        self::assertTrue($this->logger->logged('notice', 'waf.would_block'));
        self::assertSame('injection', $this->logger->at('notice')[0]['context']['rule']);
        self::assertFalse($this->logger->logged('warning'));
    }

    public function test_a_custom_rule_runs_alongside_the_defaults(): void
    {
        $this->bootWith(new WafLayer(rules: [...WafLayer::defaultRules(), new InternalHeaderRule()]));

        $this->get('/shop/products', ['HTTP_X_INTERNAL_DEBUG' => '1'])->assertForbidden();
        self::assertSame('internal-header', $this->logger->at('warning')[0]['context']['rule']);

        $this->get('/.env')->assertForbidden(); // the default rules are still on
        $this->get('/shop/products')->assertOk();
    }

    /** Your own monitoring or office network can be exempted by IP or CIDR range. */
    public function test_a_trusted_ip_bypasses_the_waf(): void
    {
        $this->bootWith(new WafLayer(trustedIps: ['10.0.0.0/8']));

        $this->get($this->sqlInjection(), ['REMOTE_ADDR' => '10.1.2.3'])->assertOk();
        $this->get($this->sqlInjection(), ['REMOTE_ADDR' => '203.0.113.7'])->assertForbidden();
    }

    /**
     * banAfter strikes inside banWindow ban the IP for banSeconds — even its clean
     * requests. The strikes and the ban live in the bound CachePort.
     */
    public function test_an_ip_is_banned_after_repeated_attacks_and_released_later(): void
    {
        $clock = new FrozenClock();
        $this->cache->now = $clock->timestamp(); // the fake cache expires keys on its own clock
        $this->bootWith(new WafLayer(banAfter: 2, banWindow: 60, banSeconds: 300, clock: $clock));

        $attacker = ['REMOTE_ADDR' => '203.0.113.7'];
        $neighbour = ['REMOTE_ADDR' => '198.51.100.20'];

        $this->get('/.env', $attacker)->assertForbidden();
        $this->get('/shop/products', $attacker)->assertOk();          // one strike: not banned yet
        $this->get('/wp-login.php', $attacker)->assertForbidden();    // second strike: banned

        $this->get('/shop/products', $attacker)->assertForbidden();   // now even clean requests
        $this->get('/shop/products', $neighbour)->assertOk();         // nobody else is affected
        self::assertSame(300, $this->logger->at('warning')[1]['context']['banned_for']);

        $clock->travelSeconds(301);
        $this->cache->now = $clock->timestamp();
        $this->get('/shop/products', $attacker)->assertOk();          // the ban has expired
    }
}
