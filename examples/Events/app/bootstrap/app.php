<?php

declare(strict_types=1);

/**
 * The application: the patients module on the default ports — SQLite file
 * var/app.sqlite for the data and audit trail, FileQueue var/queue/ for the
 * queued welcome e-mails.
 */

use Examples\Events\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
