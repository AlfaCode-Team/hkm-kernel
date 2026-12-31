<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Broken\Dangling;

use Examples\ModuleGraph\Broken\InertModule;

/** Requires a domain no registered module solves. */
final class Provider extends InertModule
{
    public function solves(): string { return 'example.dangling'; }

    public function requires(): array { return ['example.nowhere']; }
}
