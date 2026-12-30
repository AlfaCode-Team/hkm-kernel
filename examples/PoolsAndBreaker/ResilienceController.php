<?php

declare(strict_types=1);

namespace Examples\PoolsAndBreaker;

use AlfacodeTeam\CircuitBreaker\{BreakerPolicy, CircuitBreaker};
use AlfacodeTeam\CircuitBreaker\Exception\CircuitOpenException;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;
use AlfacodeTeam\Pools\Adapter\Stack;
use AlfacodeTeam\Pools\Exception\PoolTimeoutException;
use AlfacodeTeam\Pools\{Group, Pool};

final class ResilienceController
{
    public function __construct(private readonly CachePort $cache) {}

    /**
     * GET /pool/demo — five jobs share ONE connection; a third borrower of a
     * size-2 pool is refused instead of opening a third connection.
     */
    public function pool(Request $request): Response
    {
        $opened = 0;
        // Stack explicitly: the plain-PHP adapter. Coroutine is for OpenSwoole only.
        $db = new Pool('db', size: 2, init: static function () use (&$opened): string {
            return 'connection#' . ++$opened;
        }, timeout: 0.0, adapter: new Stack());

        $used = [];
        for ($i = 0; $i < 5; $i++) {
            $used[] = $db->use(static fn(string $connection): string => $connection);
        }

        $openedForFive = $opened;

        // Hold both slots, then ask for a third.
        $a = $db->pop();
        $b = $db->pop();
        try {
            $db->pop();
            $refused = false;
        } catch (PoolTimeoutException) {
            $refused = true;
        } finally {
            $db->push($a);
            $db->push($b);
        }

        // A Group borrows from several pools at once and returns them all.
        $group = (new Group())
            ->add($db)
            ->add(new Pool('cache', size: 1, init: static fn(): string => 'redis#1', adapter: new Stack()));
        $pair = $group->use(['db', 'cache'], static fn(string $d, string $c): string => $d . '+' . $c);

        return Response::json([
            'used'           => $used,
            'openedFor5Uses' => $openedForFive,
            'openedTotal'    => $opened,
            'thirdRefused'   => $refused,
            'groupBorrowed'  => $pair,
            'stats'          => $db->stats(),
        ]);
    }

    /**
     * GET /breaker/call?fail=down|declined — call the gateway through the
     * breaker. Three "down" calls open the circuit; after that the gateway is
     * not even called until the cool-down passes. "declined" never trips it.
     */
    public function call(Request $request): Response
    {
        $gateway = new PaymentGateway();
        $breaker = $this->breaker();
        $mode    = (string) $request->query('fail', '');

        try {
            $result = $breaker->call(static fn(): string => $gateway->charge(1999, $mode));
            [$status, $body] = [200, ['result' => $result]];
        } catch (CircuitOpenException $e) {
            [$status, $body] = [503, ['error' => 'circuit open', 'retryAfter' => $e->retryAfter]];
        } catch (GatewayDown $e) {
            [$status, $body] = [502, ['error' => $e->getMessage()]];
        } catch (CardDeclined $e) {
            [$status, $body] = [402, ['error' => $e->getMessage()]];
        }

        return Response::json($body + ['state' => $breaker->state()->value, 'gatewayCalled' => $gateway->calls > 0], $status);
    }

    /** GET /breaker/reset — the operator's escape hatch. */
    public function reset(Request $request): Response
    {
        $breaker = $this->breaker();
        $breaker->reset();

        return Response::json(['state' => $breaker->state()->value]);
    }

    private function breaker(): CircuitBreaker
    {
        return new CircuitBreaker(
            'payments',
            // In the cache, so the count survives between requests (processes).
            new CacheStateStore($this->cache),
            (new BreakerPolicy(threshold: 3, window: 60, cooldown: 30))->failingOn(GatewayDown::class),
        );
    }
}
