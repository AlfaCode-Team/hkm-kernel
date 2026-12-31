<?php

declare(strict_types=1);

namespace Examples\Servers\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\KernelException;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Server\ServerLimits;
use Examples\Servers\Provider;
use Examples\Support\ExampleTestCase;

/**
 * A server declared in module.json and run through $kernel->server(). Every
 * run here ends by a LIMIT (memory, lifetime, or asked) — the portable way
 * to stop one; SIGTERM does the same on POSIX but is not used in this test.
 */
final class ServersTest extends ExampleTestCase
{
    public function test_the_declared_server_is_listed_without_loading_it(): void
    {
        $servers = $this->boot(modules: [Provider::class])->server();

        self::assertTrue($servers->has('heartbeat'));
        $entry = $servers->describe('heartbeat');
        self::assertSame('Examples\\Servers\\HeartbeatServer', $entry['class']);
        self::assertSame(['memoryMb' => 256, 'seconds' => 3600], array_intersect_key($entry['restart'], ['memoryMb' => 1, 'seconds' => 1]));
    }

    /** Options reach the server through its context; "asked" ends the run cleanly. */
    public function test_options_and_flags_reach_the_server(): void
    {
        $servers = $this->boot(modules: [Provider::class])->server();

        $exit = $servers->run('heartbeat', options: ['interval-ms' => '0', 'max-ticks' => '25', 'verbose' => true]);

        self::assertSame(0, $exit);
        self::assertSame(25, $this->cache->get('heartbeat:ticks'));
        self::assertSame('asked', $servers->limits()?->reason());
        self::assertSame('asked', $this->cache->get('heartbeat:stopped'));
    }

    /**
     * A memory ceiling stops the loop at its next poll so a supervisor can start
     * a fresh process. 1 MB is below any PHP process, so it trips at once.
     */
    public function test_a_memory_ceiling_ends_the_run(): void
    {
        $servers = $this->boot(modules: [Provider::class])->server();

        $servers->run('heartbeat', limits: new ServerLimits(memoryLimitMb: 1));

        self::assertSame('memory', $servers->limits()?->reason());
        self::assertStringContainsString('1 MB ceiling', $servers->limits()->describe());
    }

    /** A lifetime ceiling: the loop runs, then exits on its own after ~1s. */
    public function test_a_lifetime_ceiling_ends_the_run(): void
    {
        $servers = $this->boot(modules: [Provider::class])->server();

        $servers->run('heartbeat', options: ['interval-ms' => '20'], limits: new ServerLimits(maxSeconds: 1));

        self::assertSame('runtime', $servers->limits()?->reason());
        self::assertGreaterThan(1, $this->cache->get('heartbeat:ticks'), 'it did loop before stopping');
    }

    public function test_an_unknown_server_is_refused_with_the_known_names(): void
    {
        $servers = $this->boot(modules: [Provider::class])->server();

        try {
            $servers->run('nope');
            self::fail('an unknown server must not start');
        } catch (KernelException $e) {
            self::assertStringContainsString('Declared servers: heartbeat', $e->getMessage());
        }
    }

    public function test_the_routes_describe_the_server_and_its_heartbeat(): void
    {
        $kernel = $this->boot(modules: [Provider::class]);

        self::assertSame('heartbeat', $this->get('/servers')->assertOk()->json()['servers'][0]['name']);
        $this->get('/heartbeat')->assertOk()->assertJsonFragment(['ticks' => 0]);

        $kernel->server()->run('heartbeat', options: ['interval-ms' => '0', 'max-ticks' => '3']);

        $this->get('/heartbeat')->assertOk()->assertJsonFragment(['ticks' => 3, 'stopped' => 'asked']);
    }
}
