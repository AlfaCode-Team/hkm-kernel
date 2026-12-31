<?php

declare(strict_types=1);

namespace Examples\FileQueue;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * Where "sent" receipts land. A real module would send mail; this one records
 * in the CachePort, so the web side (GET /receipts) and the test can see what
 * the worker — a different process when served — did.
 */
final class Outbox
{
    public function __construct(private readonly CachePort $cache) {}

    public function send(string $to): void
    {
        $this->append('outbox:sent', $to);
    }

    /** A job's failed() hook reports here once it is out of attempts. */
    public function gaveUp(string $jobId): void
    {
        $this->append('outbox:gave-up', $jobId);
    }

    /** @return list<string> */
    public function sent(): array
    {
        return $this->cache->get('outbox:sent') ?? [];
    }

    /** @return list<string> */
    public function abandoned(): array
    {
        return $this->cache->get('outbox:gave-up') ?? [];
    }

    private function append(string $key, string $value): void
    {
        $this->cache->set($key, [...($this->cache->get($key) ?? []), $value]);
    }
}
