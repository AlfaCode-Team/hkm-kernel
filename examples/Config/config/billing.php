<?php

declare(strict_types=1);

/*
 * The PROJECT's billing config. It names only what it changes; everything
 * else comes from Billing/config/billing.php, the module's defaults.
 *
 *   - currency          replaces the module's 'EUR'
 *   - retry.times       replaces 3 inside the retry map; retry.sleep_ms is kept
 *   - gateways          a LIST, so it replaces the module's list entirely
 */
return [
    'currency' => 'USD',
    'retry'    => ['times' => 5],
    'gateways' => ['adyen'],
];
