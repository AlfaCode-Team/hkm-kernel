<?php

declare(strict_types=1);

namespace Examples\HelloModule;

/** The module's one service. Bound in Provider::register(), injected into the controller. */
final class Greeter
{
    public function greet(string $name): string
    {
        return 'Hello, ' . $name . '!';
    }
}
