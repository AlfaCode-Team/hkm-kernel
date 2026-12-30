<?php

declare(strict_types=1);

namespace Examples\Container\Discounts;

/** The discounts module's published contract. */
interface DiscountPolicy
{
    public function name(): string;

    public function apply(int $cents): int;
}
