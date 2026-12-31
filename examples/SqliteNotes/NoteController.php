<?php

declare(strict_types=1);

namespace Examples\SqliteNotes;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/** HTTP in, HTTP out. Everything else is the service's job. */
final class NoteController
{
    public function __construct(private readonly NoteService $notes) {}

    public function index(Request $request): Response
    {
        return Response::json(['notes' => $this->notes->all()]);
    }

    public function create(Request $request): Response
    {
        $errors = $this->validate($request, ['slug', 'title']);
        if ($errors !== []) {
            return Response::unprocessable($errors);
        }

        $tags = $request->input('tags', []);

        return Response::json($this->notes->create(
            $request->string('slug'),
            $request->string('title'),
            $request->string('body'),
            is_array($tags) ? array_values(array_map('strval', $tags)) : [],
        ), 201);
    }

    public function show(Request $request, string $id): Response
    {
        $note = $this->notes->find((int) $id);

        return $note === null ? Response::notFound() : Response::json($note);
    }

    public function update(Request $request, string $id): Response
    {
        $errors = $this->validate($request, ['title']);
        if ($errors !== []) {
            return Response::unprocessable($errors);
        }

        $note = $this->notes->update((int) $id, $request->string('title'), $request->string('body'));

        return $note === null ? Response::notFound() : Response::json($note);
    }

    public function destroy(Request $request, string $id): Response
    {
        return $this->notes->delete((int) $id) ? Response::noContent() : Response::notFound();
    }

    /** PUT by slug: create it the first time, replace it every time after. */
    public function save(Request $request, string $slug): Response
    {
        $errors = $this->validate($request, ['title']);
        if ($errors !== []) {
            return Response::unprocessable($errors);
        }

        return Response::json($this->notes->save($slug, $request->string('title'), $request->string('body')));
    }

    /**
     * @param list<string> $required
     * @return array<string, string>
     */
    private function validate(Request $request, array $required): array
    {
        $errors = [];
        foreach ($required as $field) {
            if (!$request->filled($field)) {
                $errors[$field] = "The {$field} field is required.";
            }
        }

        return $errors;
    }
}
