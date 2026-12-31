<?php

declare(strict_types=1);

namespace Examples\Container\Shop;

/**
 * REQUEST-SCOPED state. Bound with singleton() in the module container, so it
 * is shared by everything inside one request and thrown away with it. Under a
 * long-running worker (OpenSwoole) this is what keeps one request's counters,
 * user or transaction from leaking into the next.
 */
final class RequestTally
{
    private int $hits = 0;

    public function hit(): void
    {
        $this->hits++;
    }

    public function hits(): int
    {
        return $this->hits;
    }
}
