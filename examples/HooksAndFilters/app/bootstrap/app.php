<?php

declare(strict_types=1);

/**
 * The shop module brings the hooks and the "stamp"/"throttle" filters; the
 * reports module uses "throttle" (requiresFilters) without owning it.
 * The throttle counts in the file cache under var/cache/.
 */

use Examples\HooksAndFilters\Reports\Provider as Reports;
use Examples\HooksAndFilters\Shop\Provider as Shop;
use Examples\Support\ExampleApp;

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Shop::class, Reports::class],
);
