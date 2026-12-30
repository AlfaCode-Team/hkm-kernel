<?php

declare(strict_types=1);

namespace Examples\HelloModule;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/**
 * A plain controller: the kernel autowires its constructor from the module's
 * container, and passes each action ($request, ...$routeParameters).
 */
final class HelloController
{
    public function __construct(private readonly Greeter $greeter) {}

    public function index(Request $request): Response
    {
        return Response::json(['message' => $this->greeter->greet('world')]);
    }

    /** {name:alpha} has already been checked by the router: letters only. */
    public function greet(Request $request, string $name): Response
    {
        return Response::json(['message' => $this->greeter->greet($name)]);
    }
}
