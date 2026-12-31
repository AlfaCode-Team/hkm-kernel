<?php

declare(strict_types=1);

namespace Examples\OpenApiSpec;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** A tiny API to document. The spec is generated from its routes, not written by hand. */
final class BookController
{
    private const BOOKS = [
        1 => ['id' => 1, 'title' => 'Dune', 'author' => 'frank-herbert'],
        2 => ['id' => 2, 'title' => 'Emma', 'author' => 'jane-austen'],
    ];

    public function index(Request $request): Response
    {
        return Response::json(['books' => array_values(self::BOOKS)]);
    }

    public function show(Request $request, string $id): Response
    {
        $book = self::BOOKS[(int) $id] ?? null;

        return $book === null ? Response::json(['error' => 'not found'], 404) : Response::json($book);
    }

    public function author(Request $request, string $slug): Response
    {
        return Response::json(['author' => $slug]);
    }

    public function create(Request $request): Response
    {
        return Response::json(['created' => true], 201);
    }

    /** Internal: left out of the published spec with excludePrefixes. */
    public function health(Request $request): Response
    {
        return Response::json(['ok' => true]);
    }
}
