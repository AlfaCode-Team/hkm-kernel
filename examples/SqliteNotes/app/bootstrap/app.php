<?php

declare(strict_types=1);

/**
 * The application: the notes module on the default ports. DatabasePort is the
 * SQLite file var/app.sqlite (ExampleApp's default); the module creates its
 * tables there on first use.
 */

use Examples\SqliteNotes\Provider;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
);
