<?php

declare(strict_types=1);

/*
 * The module's DEFAULTS, read as the `billing.*` group (the file name is the
 * group). A project's own config/billing.php is deep-merged over this, so it
 * only has to name what it changes.
 *
 * env() is read when the manifest is compiled at boot; module.json's config[]
 * has already checked those variables exist and have the right type.
 */
return [
    'currency' => 'EUR',
    'retry'    => ['times' => 3, 'sleep_ms' => 100],
    'gateways' => ['stripe', 'paypal'],
    'timeout'  => (int) env('BILLING_TIMEOUT', '30'),
    // Optional in module.json, so the default lives here.
    'region'   => env('BILLING_REGION', 'eu-west'),
];
