<?php

declare(strict_types=1);

namespace Examples\Container\Shop;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use Examples\Container\Discounts\DiscountPolicy;
use Examples\Container\ExchangeRates;

/**
 * Every constructor argument is autowired from the request's ModuleContainer:
 *  - ExchangeRates     → delegated to the CoreContainer (app lifetime)
 *  - RequestTally/Cart → this module's request-scoped bindings
 *  - ?DiscountPolicy   → OPTIONAL: null unless the discounts module is in this
 *                        request's graph (the route opts in with "requires")
 */
final class ShopController
{
    public function __construct(
        private readonly ExchangeRates $rates,
        private readonly RequestTally $tally,
        private readonly Cart $cart,
        private readonly ?DiscountPolicy $discounts = null,
    ) {}

    public function quote(Request $request, string $amount): Response
    {
        $this->tally->hit();
        $this->cart->add();

        $usd = (int) $amount;
        $net = $this->discounts?->apply($usd) ?? $usd;

        return Response::json([
            'usd'      => $net,
            'eur'      => $this->rates->convert($net, 'EUR'),
            'discount' => $this->discounts?->name(),
            'tally'    => $this->tally->hits(),
        ]);
    }
}
