<?php

declare(strict_types=1);

/**
 * The worker: a separate process that drains the queue the web requests fill.
 *
 *   php examples/FileQueue/app/worker/run.php            # 50 loop turns, then exit
 *   php examples/FileQueue/app/worker/run.php 0          # run until stopped (Ctrl+C)
 *
 * Bounded by default so trying it never leaves a process behind. In
 * production a supervisor (systemd, `hkm service`) keeps it running.
 */

require dirname(__DIR__, 4) . '/vendor/autoload.php';

/** @var AlfacodeTeam\PhpServicePlatform\Kernel\Kernel $kernel */
$kernel = require dirname(__DIR__) . '/bootstrap/app.php';

$iterations = (int) ($argv[1] ?? 50);

$kernel->workerLoop()->run(maxIterations: $iterations, memoryLimitMb: 128);

fwrite(STDOUT, "worker stopped after at most {$iterations} turns\n");
