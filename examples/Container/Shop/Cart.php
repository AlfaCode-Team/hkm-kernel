<?php

declare(strict_types=1);

namespace Examples\Container\Shop;

/** A second consumer of RequestTally, proving both get the SAME instance within a request. */
final class Cart
{
    public function __construct(private readonly RequestTally $tally) {}

    public function add(): void
    {
        $this->tally->hit();
    }
}
