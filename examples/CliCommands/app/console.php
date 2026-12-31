<?php

declare(strict_types=1);

/**
 * The console entry point:
 *
 *   php examples/CliCommands/app/console.php list
 *   php examples/CliCommands/app/console.php greet Ada --shout --times=2
 *   php examples/CliCommands/app/console.php stock:add pen 5
 *   php examples/CliCommands/app/console.php stock:show pen
 *
 * The exit code is the command's: 0 success, 1 failure, 2 invalid input.
 */

require dirname(__DIR__, 3) . '/vendor/autoload.php';

/** @var \AlfacodeTeam\PhpServicePlatform\Kernel\Kernel $kernel */
$kernel = require __DIR__ . '/bootstrap/app.php';

exit($kernel->cli()->run($argv));
