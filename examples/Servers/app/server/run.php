<?php

declare(strict_types=1);

/**
 * Run the declared `heartbeat` server in this process, bounded by limits.
 *
 *   php examples/Servers/app/server/run.php                    # 10 seconds
 *   php examples/Servers/app/server/run.php --seconds=30 --interval-ms=500 --verbose
 *
 * The lifetime ceiling makes it stop on its own on every OS; on Linux/macOS
 * with ext-pcntl, Ctrl+C (SIGINT) also stops it cleanly between ticks. While
 * it runs, GET /heartbeat on the served app shows the counter moving.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Server\ServerLimits;

require dirname(__DIR__, 4) . '/vendor/autoload.php';

/** @var AlfacodeTeam\PhpServicePlatform\Kernel\Kernel $kernel */
$kernel = require dirname(__DIR__) . '/bootstrap/app.php';

// --name=value becomes an option, a bare --flag becomes true.
$options = [];
foreach (array_slice($argv, 1) as $arg) {
    if (str_starts_with($arg, '--')) {
        [$key, $value] = array_pad(explode('=', substr($arg, 2), 2), 2, true);
        $options[$key] = $value;
    }
}

$seconds = max(1, (int) ($options['seconds'] ?? 10));
unset($options['seconds']);

$servers = $kernel->server();
$exit    = $servers->run('heartbeat', $options, new ServerLimits(memoryLimitMb: 128, maxSeconds: $seconds));

fwrite(STDOUT, 'heartbeat ' . $servers->limits()?->describe() . PHP_EOL);

exit($exit);
