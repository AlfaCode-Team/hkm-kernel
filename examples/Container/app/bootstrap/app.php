<?php

declare(strict_types=1);

/**
 * Shop + Discounts, and ExchangeRates as a LAZY core service: the Closure runs
 * on the first request that needs it, never at boot.
 */

use Examples\Container\Discounts\Provider as Discounts;
use Examples\Container\ExchangeRates;
use Examples\Container\Shop\Provider as Shop;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Shop::class, Discounts::class],
    ports:   [ExchangeRates::class => static fn (): ExchangeRates => new ExchangeRates(['EUR' => 90])],
);
