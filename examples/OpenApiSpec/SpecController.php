<?php

declare(strict_types=1);

namespace Examples\OpenApiSpec;

use AlfacodeTeam\PhpServicePlatform\Kernel\Boot\ManifestReader;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Spec\RouteSpecGenerator;

/**
 * Serves the OpenAPI document live, built from the route manifest the kernel
 * compiled at boot. It cannot drift from the routing: the manifest IS what the
 * router matches against.
 */
final class SpecController
{
    public function show(Request $request): Response
    {
        $generator = new RouteSpecGenerator(
            title:           'Library API',
            version:         '1.0.0',
            excludePrefixes: ['/internal', '/openapi.json'],
            serverUrl:       'http://' . ($request->header('Host') ?? 'localhost') . '/',
        );

        return Response::json(
            $generator->generate(ManifestReader::readCompiled('route-manifest.php'))->toArray(),
        );
    }
}
