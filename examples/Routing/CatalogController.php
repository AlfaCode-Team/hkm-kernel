<?php

declare(strict_types=1);

namespace Examples\Routing;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/**
 * Each action just echoes what the router handed it. There is no validation in
 * here on purpose: by the time an action runs, the `{name:type}` in module.json
 * has already refused anything of the wrong shape with a 404.
 */
final class CatalogController
{
    public function index(Request $request): Response
    {
        return Response::json(['route' => 'index']);
    }

    public function store(Request $request): Response
    {
        return Response::json(['route' => 'store'], 201);
    }

    /** Untyped `{id}`: any single path segment. */
    public function item(Request $request, string $id): Response
    {
        return Response::json(['route' => 'item', 'id' => $id]);
    }

    /** A static path: wins over `/items/{id}` whatever the declaration order. */
    public function latest(Request $request): Response
    {
        return Response::json(['route' => 'latest']);
    }

    public function product(Request $request, string $id): Response
    {
        return Response::json(['route' => 'product', 'id' => $id]);
    }

    public function brand(Request $request, string $name): Response
    {
        return Response::json(['route' => 'brand', 'name' => $name]);
    }

    public function article(Request $request, string $slug): Response
    {
        return Response::json(['route' => 'article', 'slug' => $slug]);
    }

    public function order(Request $request, string $id): Response
    {
        return Response::json(['route' => 'order', 'id' => $id]);
    }

    public function sorted(Request $request, string $dir): Response
    {
        return Response::json(['route' => 'sorted', 'dir' => $dir]);
    }

    /** `{year?}` is optional: an omitted parameter arrives as ''. */
    public function archive(Request $request, string $year): Response
    {
        return Response::json(['route' => 'archive', 'year' => $year === '' ? 'all' : $year]);
    }

    /** `{file:path}` crosses '/', but the router never hands over a '..'. */
    public function file(Request $request, string $file): Response
    {
        return Response::json(['route' => 'file', 'file' => $file]);
    }
}
