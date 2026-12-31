<?php

declare(strict_types=1);

namespace Examples\CacheAndLocks;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * Application code that knows only the PORT, never the adapter.
 *
 * Nothing here says "file" or "memory" or "Redis": swapping the adapter is a
 * one-line change where the port is bound, and this class does not move.
 */
final class ReportCache
{
    /** How many times the expensive build actually ran (to show remember() caching it). */
    public int $builds = 0;

    public function __construct(private readonly CachePort $cache) {}

    /** Build once, serve from the cache until the TTL runs out. */
    public function daily(string $day): array
    {
        return $this->cache->remember('report:' . $day, 3600, function () use ($day): array {
            $this->builds++;

            return ['day' => $day, 'total' => 42];
        });
    }

    /**
     * Run $work only if no other worker is already running it.
     *
     * The TTL (60s) bounds the damage if this process dies while holding the
     * lock: the lock expires instead of blocking the job forever.
     *
     * @return bool false when someone else holds the lock
     */
    public function rebuildExclusively(callable $work): bool
    {
        $lock = $this->cache->lock('report:rebuild', 60);

        if (!$lock->acquire()) {
            return false;
        }

        try {
            $work();

            return true;
        } finally {
            $lock->release();
        }
    }
}
