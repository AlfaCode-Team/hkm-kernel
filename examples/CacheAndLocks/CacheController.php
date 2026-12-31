<?php

declare(strict_types=1);

namespace Examples\CacheAndLocks;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * The CachePort is whatever app/bootstrap/app.php bound — FileCache in this
 * example, so values survive between requests (each request is a fresh PHP
 * process under php -S or FPM).
 */
final class CacheController
{
    public function __construct(private readonly CachePort $cache) {}

    /** GET /cache/hits — a counter that survives between requests. */
    public function hits(Request $request): Response
    {
        return Response::json(['hits' => $this->cache->increment('demo:hits')]);
    }

    /** GET /cache/report — remember(): built on the first request, served from the cache after. */
    public function report(Request $request): Response
    {
        $fromCache = $this->cache->has('report:2026-12-30');
        $report    = (new ReportCache($this->cache))->daily('2026-12-30');

        return Response::json(['report' => $report, 'fromCache' => $fromCache]);
    }

    /** GET /cache/lock — one owner at a time; the owner token releases it. */
    public function lock(Request $request): Response
    {
        $mine   = $this->cache->lock('demo:job', 30);
        $theirs = $this->cache->lock('demo:job', 30);

        $acquired       = $mine->acquire();
        $secondRefused  = !$theirs->acquire();
        $restoredRelease = $this->cache->restoreLock('demo:job', $mine->owner())->release();

        return Response::json([
            'acquired'        => $acquired,
            'secondRefused'   => $secondRefused,
            'releasedByToken' => $restoredRelease,
        ]);
    }

    /** GET /cache/flush — start over. */
    public function flush(Request $request): Response
    {
        return Response::json(['flushed' => $this->cache->flush()]);
    }
}
