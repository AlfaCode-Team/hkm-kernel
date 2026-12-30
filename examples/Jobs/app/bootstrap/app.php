<?php

declare(strict_types=1);

/**
 * The application: the reports module on the default ports — FileQueue in
 * var/queue/ (so a job pushed by a web request is there for the worker process)
 * and the SQLite file var/app.sqlite for the results.
 *
 * JOB_SIGNING_SECRET is left unset: FileQueue does not sign envelopes, and a
 * worker with a secret refuses every unsigned job. tests/SigningQueue.php shows
 * the adapter side of signing.
 */

use Examples\Jobs\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
