<?php

declare(strict_types=1);

namespace Examples\ModuleGraph\Broken\CycleA;

use Examples\ModuleGraph\Broken\InertModule;

/** Requires B, which requires A back. */
final class Provider extends InertModule
{
    public function solves(): string { return 'example.cycle.a'; }

    public function requires(): array { return ['example.cycle.b']; }
}
