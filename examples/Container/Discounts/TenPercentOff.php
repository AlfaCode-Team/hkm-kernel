<?php

declare(strict_types=1);

namespace Examples\Container\Discounts;

final class TenPercentOff implements DiscountPolicy
{
    public function name(): string
    {
        return 'ten-percent-off';
    }

    public function apply(int $cents): int
    {
        return intdiv($cents * 90, 100);
    }
}
