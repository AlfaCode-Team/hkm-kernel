<?php

declare(strict_types=1);

namespace Examples\Config\Billing;

use AlfacodeTeam\PhpServicePlatform\Kernel\Config\Repository;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/**
 * Configuration arrives by type-hint, like any other dependency: no global,
 * no file lookup, and a test can hand it a Repository of its own.
 */
final class SettingsController
{
    public function __construct(private readonly Repository $config) {}

    public function show(Request $request): Response
    {
        return Response::json([
            'currency' => $this->config->get('billing.currency'),
            'retries'  => $this->config->get('billing.retry.times'),
            'gateways' => $this->config->get('billing.gateways'),
            'timeout'  => $this->config->get('billing.timeout'),
            'region'   => $this->config->get('billing.region'),
        ]);
    }
}
