<?php

declare(strict_types=1);

/**
 * The application. QueuePort is FileQueue under var/queue (ExampleApp's
 * default): web requests push, app/worker/run.php pops — two processes, one
 * queue, no broker to install.
 */

use Examples\FileQueue\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
