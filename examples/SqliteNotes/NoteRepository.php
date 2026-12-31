<?php

declare(strict_types=1);

namespace Examples\SqliteNotes;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

/**
 * The only class that writes SQL. It talks to DatabasePort, never to PDO, so
 * swapping SQLite for MySQL or Postgres is a change to the port binding alone.
 */
final class NoteRepository
{
    public function __construct(private readonly DatabasePort $db) {}

    /** @return list<array<string, mixed>> */
    public function all(): array
    {
        return $this->db->query('SELECT id, slug, title, body FROM notes ORDER BY id');
    }

    /** @return array<string, mixed>|null */
    public function find(int $id): ?array
    {
        return $this->db->queryOne('SELECT id, slug, title, body FROM notes WHERE id = :id', ['id' => $id]);
    }

    /** @return array<string, mixed>|null */
    public function findBySlug(string $slug): ?array
    {
        return $this->db->queryOne('SELECT id, slug, title, body FROM notes WHERE slug = :slug', ['slug' => $slug]);
    }

    public function insert(string $slug, string $title, string $body): int
    {
        $this->db->execute(
            'INSERT INTO notes (slug, title, body) VALUES (:slug, :title, :body)',
            ['slug' => $slug, 'title' => $title, 'body' => $body],
        );

        return (int) $this->db->lastInsertId();
    }

    public function addTag(int $noteId, string $tag): void
    {
        $this->db->execute('INSERT INTO note_tags (note_id, tag) VALUES (:id, :tag)', ['id' => $noteId, 'tag' => $tag]);
    }

    /** @return int rows changed: 0 means there was no such note */
    public function update(int $id, string $title, string $body): int
    {
        return $this->db->execute(
            'UPDATE notes SET title = :title, body = :body WHERE id = :id',
            ['id' => $id, 'title' => $title, 'body' => $body],
        );
    }

    public function delete(int $id): int
    {
        $this->db->execute('DELETE FROM note_tags WHERE note_id = :id', ['id' => $id]);

        return $this->db->execute('DELETE FROM notes WHERE id = :id', ['id' => $id]);
    }

    /**
     * Insert-or-update by slug, in ONE atomic statement. DatabasePort::upsert()
     * compiles the dialect (ON CONFLICT here, ON DUPLICATE KEY on MySQL), so the
     * repository never hand-writes it.
     */
    public function upsertBySlug(string $slug, string $title, string $body): void
    {
        $this->db->upsert('notes', ['slug' => $slug, 'title' => $title, 'body' => $body], ['slug']);
    }
}
