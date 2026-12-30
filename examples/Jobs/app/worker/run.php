<?php

declare(strict_types=1);

/**
 * The worker: a separate process that takes jobs off the queue and runs them.
 *
 *   php examples/Jobs/app/worker/run.php        # run what is queued now, then exit
 *   php examples/Jobs/app/worker/run.php 25     # take at most 25 jobs
 *
 * maxIterations bounds the loop. In production you would run it unbounded under
 * a supervisor (systemd, Docker, NSSM on Windows), which restarts it on exit.
 */

require dirname(__DIR__, 4) . '/vendor/autoload.php';

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\QueuePort;

/** @var \AlfacodeTeam\PhpServicePlatform\Kernel\Kernel $kernel */
$kernel = require dirname(__DIR__) . '/bootstrap/app.php';
$loop   = $kernel->workerLoop();
$queue  = $kernel->container()->make(QueuePort::class);

// Default: exactly the jobs waiting now, so the loop never sits idle.
$max = isset($argv[1]) ? max(1, (int) $argv[1]) : max(1, $queue->size('reports'));

$before = $queue->size('reports');
$loop->run(maxIterations: $max, queue: 'reports');

echo "took up to {$max} job(s); waiting before: {$before}, after: {$queue->size('reports')}" . PHP_EOL;
echo 'retried jobs wait for their backoff; see GET /reports for the results' . PHP_EOL;
