<?php

declare(strict_types=1);

/**
 * The ward module plus an error pipeline: critical and warning failures page
 * on-call (one JSON line each in var/logs/pages.log); every failure, whatever
 * its severity, also lands in var/logs/errors.log through the fallback.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Error\ErrorPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Error\Notifiers\FileNotifier;
use AlfacodeTeam\PhpServicePlatform\Kernel\Kernel;
use Examples\ErrorHandling\OnCallPager;
use Examples\ErrorHandling\Provider;
use Examples\Support\ExampleApp;

$root = dirname(__DIR__, 2);
$logs = $root . '/var/logs';
if (!is_dir($logs)) {
    mkdir($logs, 0775, true);
}

$file = new FileNotifier($logs . '/errors.log');

return ExampleApp::build(
    root:      $root,
    modules:   [Provider::class],
    configure: static fn (Kernel $builder): Kernel => $builder->withErrorPipeline(
        ErrorPipeline::notifiers([new OnCallPager($logs . '/pages.log')])
            ->fallback($file)   // always runs, whatever the rules say
            ->rules([
                'critical' => ['pager'],
                'warning'  => ['pager'],
                'info'     => [],
            ]),
    ),
);
