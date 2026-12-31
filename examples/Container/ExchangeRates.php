<?php

declare(strict_types=1);

namespace Examples\Container;

/**
 * An APP-LIFETIME service: stateless, expensive to build (imagine it loads a
 * rate table), so it belongs in the CoreContainer and is built at most once.
 * The project binds it with withPorts([ExchangeRates::class => fn() => ...]).
 */
final class ExchangeRates
{
    /** @param array<string, int> $percentOfUsd */
    public function __construct(private readonly array $percentOfUsd = ['EUR' => 90]) {}

    public function convert(int $usdCents, string $currency): int
    {
        return intdiv($usdCents * ($this->percentOfUsd[$currency] ?? 100), 100);
    }
}
