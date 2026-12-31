<?php

declare(strict_types=1);

namespace Examples\ModuleGraph;

/**
 * Which module register() calls ran in the last request.
 *
 * Static on purpose: providers are built by the kernel, not by the test, so a
 * test needs a place outside them to read. Reset before every request you assert.
 */
final class LoadLog
{
    /** @var list<string> solves domains, in the order register() ran */
    public static array $registered = [];

    public static function reset(): void
    {
        self::$registered = [];
    }
}
