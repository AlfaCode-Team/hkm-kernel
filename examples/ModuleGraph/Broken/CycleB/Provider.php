<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Broken\CycleB;

use Examples\ModuleGraph\Broken\InertModule;

/** Requires A, which requires B back. */
final class Provider extends InertModule
{
    public function solves(): string { return 'example.cycle.b'; }

    public function requires(): array { return ['example.cycle.a']; }
}
