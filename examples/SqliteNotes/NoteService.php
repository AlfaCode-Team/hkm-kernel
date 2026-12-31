<?php

declare(strict_types=1);

namespace Examples\SqliteNotes;

use AlfacodeTeam\PhpServicePlatform\Kernel\Database\TransactionManager;
use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\ServiceException;

/**
 * Owns the transaction boundary. A note and its tags are one unit of work:
 * either both are saved or neither is.
 */
final class NoteService
{
    public function __construct(
        private readonly NoteRepository $notes,
        private readonly TransactionManager $transaction,
    ) {}

    /** @return list<array<string, mixed>> */
    public function all(): array
    {
        return $this->notes->all();
    }

    /** @return array<string, mixed>|null */
    public function find(int $id): ?array
    {
        return $this->notes->find($id);
    }

    /**
     * @param list<string> $tags
     * @return array<string, mixed>
     */
    public function create(string $slug, string $title, string $body, array $tags): array
    {
        $this->transaction->begin();

        try {
            $id = $this->notes->insert($slug, $title, $body);

            foreach ($tags as $tag) {
                $this->notes->addTag($id, $tag);
            }

            $this->transaction->commit();
        } catch (\Throwable $e) {
            // The note row was already inserted when a tag failed. Rolling back
            // removes it too: no half-saved note is ever visible.
            $this->transaction->rollback();

            throw new ServiceException('note.create.failed', layer: 'service.notes', previous: $e);
        }

        return ['id' => $id, 'slug' => $slug, 'title' => $title, 'body' => $body];
    }

    /** @return array<string, mixed>|null null when there is no such note */
    public function update(int $id, string $title, string $body): ?array
    {
        $this->transaction->begin();

        try {
            $changed = $this->notes->update($id, $title, $body);
            $this->transaction->commit();
        } catch (\Throwable $e) {
            $this->transaction->rollback();

            throw new ServiceException('note.update.failed', layer: 'service.notes', previous: $e);
        }

        return $changed === 0 ? null : $this->notes->find($id);
    }

    public function delete(int $id): bool
    {
        $this->transaction->begin();

        try {
            $deleted = $this->notes->delete($id);
            $this->transaction->commit();
        } catch (\Throwable $e) {
            $this->transaction->rollback();

            throw new ServiceException('note.delete.failed', layer: 'service.notes', previous: $e);
        }

        return $deleted > 0;
    }

    /** @return array<string, mixed> the note as it is now stored */
    public function save(string $slug, string $title, string $body): array
    {
        $this->notes->upsertBySlug($slug, $title, $body);

        return (array) $this->notes->findBySlug($slug);
    }
}
