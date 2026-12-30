<?php

declare(strict_types=1);

namespace Examples\Servers;

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Server\Contracts\ServerContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Server\ServerContext;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * A long-running process that owns its own loop — the kernel's fourth surface.
 *
 * The whole contract is: loop until $context->shouldStop(), then return an
 * exit code. shouldStop() turns true on SIGTERM (where pcntl exists), on the
 * memory or lifetime ceiling, or when asked — so the server never needs to
 * know WHY, and a supervisor can always restart a fresh process cleanly.
 *
 * Each tick writes to the CachePort, so the web side (GET /heartbeat) can see
 * the server is alive: with FileCache that works across processes.
 */
final class HeartbeatServer implements ServerContract
{
    private bool $stopping = false;

    public function __construct(private readonly CachePort $cache) {}

    public function serve(ServerContext $context): int
    {
        // Options come from the caller (server:run flags, or run.php's argv).
        $intervalMs = max(0, (int) $context->option('interval-ms', '100'));
        $maxTicks   = max(0, (int) $context->option('max-ticks', '0'));
        $verbose    = $context->flag('verbose');

        $ticks = 0;
        while (!$this->stopping && !$context->shouldStop()) {
            $ticks++;
            $this->cache->set('heartbeat:ticks', $ticks);

            if ($verbose) {
                $context->info('tick', ['n' => $ticks]);  // no-op unless a LoggerPort is bound
            }

            if ($maxTicks > 0 && $ticks >= $maxTicks) {
                $context->limits->stop('asked');
            }

            if ($intervalMs > 0) {
                usleep($intervalMs * 1000);
            }
        }

        $this->cache->set('heartbeat:stopped', $context->stopReason());

        return 0;
    }

    /** Must only set a flag: it can be called from a signal handler. */
    public function stop(): void
    {
        $this->stopping = true;
    }
}
