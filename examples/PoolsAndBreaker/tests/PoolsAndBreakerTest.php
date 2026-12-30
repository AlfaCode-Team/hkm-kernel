<?php

declare(strict_types=1);

namespace Examples\PoolsAndBreaker\Tests;

use AlfacodeTeam\CircuitBreaker\{BreakerPolicy, CircuitBreaker, CircuitState};
use AlfacodeTeam\CircuitBreaker\Exception\CircuitOpenException;
use AlfacodeTeam\CircuitBreaker\Store\InMemoryStateStore;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;
use AlfacodeTeam\Pools\Adapter\Stack;
use AlfacodeTeam\Pools\Exception\{PoolTimeoutException, UnknownPoolException};
use AlfacodeTeam\Pools\{Group, Pool};
use Examples\PoolsAndBreaker\{CardDeclined, GatewayDown, PaymentGateway, Provider};
use Examples\Support\ExampleTestCase;
use Project\Infrastructure\FileCache;

/**
 * Pools: reuse a few expensive resources instead of opening one per call, and
 * never more than `size`. Circuit breaker: stop hammering a dependency that is
 * down, and let it recover with a single trial call.
 */
final class PoolsAndBreakerTest extends ExampleTestCase
{
    // ── Pool ─────────────────────────────────────────────────────────────────

    public function test_use_reuses_a_resource_instead_of_opening_new_ones(): void
    {
        $opened = 0;
        $pool = new Pool('db', 2, static function () use (&$opened): \stdClass {
            $opened++;

            return new \stdClass();
        }, adapter: new Stack());

        $first = $pool->use(static fn(\stdClass $c): \stdClass => $c);
        $again = $pool->use(static fn(\stdClass $c): \stdClass => $c);

        self::assertSame($first, $again, 'the same connection came back');
        self::assertSame(1, $opened, 'created lazily, only once');
        self::assertSame(['idle' => 1, 'active' => 0], array_intersect_key($pool->stats(), ['idle' => 1, 'active' => 1]));
    }

    public function test_the_size_is_never_exceeded(): void
    {
        $pool = new Pool('db', 2, static fn(): \stdClass => new \stdClass(), timeout: 0.0, adapter: new Stack());

        $a = $pool->pop();
        $b = $pool->pop();
        self::assertSame(2, $pool->stats()['active']);

        try {
            $pool->pop();
            self::fail('a third borrower must be refused');
        } catch (PoolTimeoutException $e) {
            self::assertSame('db', $e->pool);
            self::assertSame(2, $e->size);
        }

        $pool->push($a);
        self::assertSame($a, $pool->pop(), 'available again once returned');
        $pool->push($a);
        $pool->push($b);
    }

    public function test_a_throwing_callback_still_returns_its_slot(): void
    {
        $pool = new Pool('db', 1, static fn(): \stdClass => new \stdClass(), timeout: 0.0, adapter: new Stack());

        try {
            $pool->use(static function (): never { throw new \RuntimeException('query failed'); });
        } catch (\RuntimeException) {
        }

        self::assertSame(0, $pool->stats()['active']);
        self::assertTrue($pool->use(static fn(): bool => true), 'the one slot is usable again');
    }

    public function test_a_group_borrows_from_several_pools_at_once(): void
    {
        $group = new Group();
        $group->add(new Pool('db', 1, static fn(): string => 'pdo', adapter: new Stack()));
        $group->remember('cache', static fn(): Pool => new Pool('cache', 1, static fn(): string => 'redis', adapter: new Stack()));

        self::assertSame(['db', 'cache'], $group->names());
        self::assertSame('pdo+redis', $group->use(['db', 'cache'], static fn(string $d, string $c): string => $d . '+' . $c));
        self::assertSame(0, $group->get('db')->stats()['active'], 'both returned');

        $this->expectException(UnknownPoolException::class);
        $group->get('nope');
    }

    // ── Circuit breaker (time is injected: no sleeping) ──────────────────────

    private int $now = 1_000_000;

    private function breaker(): CircuitBreaker
    {
        $clock = fn(): int => $this->now;

        return new CircuitBreaker(
            'payments',
            new InMemoryStateStore($clock),
            (new BreakerPolicy(threshold: 3, window: 60, cooldown: 30))->failingOn(GatewayDown::class),
            $clock,
        );
    }

    private static function tryThroughBreaker(CircuitBreaker $breaker, PaymentGateway $gateway, string $mode): ?\Throwable
    {
        try {
            $breaker->call(static fn(): string => $gateway->charge(100, $mode));

            return null;
        } catch (\Throwable $e) {
            return $e;
        }
    }

    public function test_the_circuit_opens_after_the_threshold_and_stops_calling(): void
    {
        $breaker = $this->breaker();
        $gateway = new PaymentGateway();

        for ($i = 0; $i < 3; $i++) {
            self::assertInstanceOf(GatewayDown::class, self::tryThroughBreaker($breaker, $gateway, 'down'), 'the real error, unwrapped');
        }
        self::assertSame(CircuitState::Open, $breaker->state());

        $refused = self::tryThroughBreaker($breaker, $gateway, '');
        self::assertInstanceOf(CircuitOpenException::class, $refused);
        self::assertSame(30, $refused->retryAfter);
        self::assertSame(3, $gateway->calls, 'the gateway was not called while open');

        $this->now += 10;
        self::assertSame(20, $breaker->retryAfter());
    }

    public function test_after_the_cooldown_one_trial_call_closes_it(): void
    {
        $breaker = $this->breaker();
        $gateway = new PaymentGateway();
        for ($i = 0; $i < 3; $i++) {
            self::tryThroughBreaker($breaker, $gateway, 'down');
        }

        $this->now += 30;
        self::assertSame(CircuitState::HalfOpen, $breaker->state());

        self::assertNull(self::tryThroughBreaker($breaker, $gateway, ''), 'the trial succeeds');
        self::assertSame(CircuitState::Closed, $breaker->state());
    }

    public function test_a_failed_trial_reopens_with_a_fresh_cooldown(): void
    {
        $breaker = $this->breaker();
        $gateway = new PaymentGateway();
        for ($i = 0; $i < 3; $i++) {
            self::tryThroughBreaker($breaker, $gateway, 'down');
        }

        $this->now += 30;
        self::tryThroughBreaker($breaker, $gateway, 'down');

        self::assertSame(CircuitState::Open, $breaker->state());
        self::assertSame(30, $breaker->retryAfter());
    }

    /** failingOn(): a declined card is the gateway WORKING. It must not trip the circuit. */
    public function test_expected_errors_do_not_trip_it(): void
    {
        $breaker = $this->breaker();
        $gateway = new PaymentGateway();

        for ($i = 0; $i < 10; $i++) {
            self::assertInstanceOf(CardDeclined::class, self::tryThroughBreaker($breaker, $gateway, 'declined'));
        }

        self::assertSame(CircuitState::Closed, $breaker->state());
    }

    // ── Over HTTP, state shared through the CachePort ────────────────────────

    public function test_the_breaker_state_survives_between_requests(): void
    {
        $this->boot(modules: [Provider::class], ports: [CachePort::class => new FileCache($this->path('var/cache'))]);

        $this->get('/breaker/call?fail=declined')->assertStatus(402)->assertJsonFragment(['state' => 'closed']);
        $this->get('/breaker/call?fail=down')->assertStatus(502);
        $this->get('/breaker/call?fail=down')->assertStatus(502);
        $this->get('/breaker/call?fail=down')->assertStatus(502)->assertJsonFragment(['state' => 'open']);

        $this->get('/breaker/call')->assertStatus(503)->assertJsonFragment(['gatewayCalled' => false]);

        $this->get('/breaker/reset')->assertOk()->assertJsonFragment(['state' => 'closed']);
        $this->get('/breaker/call')->assertOk()->assertJsonFragment(['result' => 'charged 1999']);
    }

    public function test_the_pool_demo_route(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/pool/demo')->assertOk()->assertJsonFragment([
            'openedFor5Uses' => 1,
            'openedTotal'    => 2,
            'thirdRefused'   => true,
        ]);
    }
}
