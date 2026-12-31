<?php

declare(strict_types=1);

namespace Examples\PoolsAndBreaker;

use AlfacodeTeam\CircuitBreaker\StateStore;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * The breaker's state kept in the application's CachePort.
 *
 * Why: InMemoryStateStore lives and dies with one PHP process, so under
 * PHP-FPM every request would start with a closed circuit and the breaker
 * would never trip. Through the cache, every process sees the same circuit —
 * with FileCache on one host, with a Redis adapter across many.
 *
 * Not atomic across processes (has-then-set): fine for an example, and the
 * worst case is one extra counted failure. A Redis store would use INCR.
 */
final class CacheStateStore implements StateStore
{
    public function __construct(private readonly CachePort $cache) {}

    public function increment(string $key, int $ttl): int
    {
        if (!$this->cache->has($key)) {
            $this->cache->set($key, 1, $ttl);

            return 1;
        }

        return $this->cache->increment($key);
    }

    public function get(string $key): ?string
    {
        $value = $this->cache->get($key);

        return $value === null ? null : (string) $value;
    }

    public function set(string $key, string $value, int $ttl): void
    {
        $this->cache->set($key, $value, $ttl);
    }

    public function delete(string $key): void
    {
        $this->cache->delete($key);
    }
}
