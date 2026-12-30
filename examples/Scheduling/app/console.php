<?php

declare(strict_types=1);

/**
 * The console entry point:
 *
 *   php examples/Scheduling/app/console.php schedule:list
 *   php examples/Scheduling/app/console.php schedule:run           (what the crontab line runs every minute)
 *   php examples/Scheduling/app/console.php schedule:run --task=reports.nightly
 *   php examples/Scheduling/app/console.php sessions:prune --older-than=30
 *
 * The exit code is the command's: 0 success, 1 failure, 2 invalid input.
 */

require dirname(__DIR__, 3) . '/vendor/autoload.php';

/** @var \AlfacodeTeam\PhpServicePlatform\Kernel\Kernel $kernel */
$kernel = require __DIR__ . '/bootstrap/app.php';

exit($kernel->cli()->run($argv));
