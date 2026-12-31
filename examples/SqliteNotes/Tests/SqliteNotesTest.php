<?php

declare(strict_types=1);

namespace Examples\SqliteNotes\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;
use Examples\SqliteNotes\NotesSchema;
use Examples\SqliteNotes\Provider;
use Examples\Support\ExampleTestCase;
use Project\Infrastructure\PdoDatabase;

/**
 * A real database behind the DatabasePort: every assertion about "is the row
 * there?" is answered by SQLite itself, not by a fake's statement log.
 */
final class SqliteNotesTest extends ExampleTestCase
{
    private PdoDatabase $sqlite;

    protected function setUp(): void
    {
        if (!extension_loaded('pdo_sqlite')) {
            self::markTestSkipped('pdo_sqlite is not installed.');
        }

        parent::setUp();

        // In memory: nothing on disk, so nothing for Windows to hold open.
        $this->sqlite = new PdoDatabase('sqlite::memory:');
        NotesSchema::install($this->sqlite);

        $this->boot(modules: [Provider::class], ports: [DatabasePort::class => $this->sqlite]);
    }

    public function test_a_note_is_created_with_201_and_stored(): void
    {
        $this->postJson('/notes', ['slug' => 'first', 'title' => 'First', 'body' => 'Hello'])
            ->assertCreated()
            ->assertJsonFragment(['slug' => 'first', 'title' => 'First']);

        self::assertSame(1, $this->rows('notes'));
    }

    public function test_the_list_and_one_note_are_read_back(): void
    {
        $id = $this->postJson('/notes', ['slug' => 'a', 'title' => 'A'])->json()['id'];
        $this->postJson('/notes', ['slug' => 'b', 'title' => 'B']);

        $list = $this->get('/notes')->assertOk()->json()['notes'];
        self::assertSame(['a', 'b'], array_column($list, 'slug'));

        $this->get('/notes/' . $id)->assertOk()->assertJsonFragment(['title' => 'A']);
    }

    public function test_a_note_is_updated_with_put(): void
    {
        $id = $this->postJson('/notes', ['slug' => 'draft', 'title' => 'Draft'])->json()['id'];

        $this->put('/notes/' . $id, ['title' => 'Final', 'body' => 'Done'])
            ->assertOk()
            ->assertJsonFragment(['title' => 'Final', 'body' => 'Done']);

        self::assertSame('Final', $this->sqlite->queryOne('SELECT title FROM notes WHERE id = ?', [$id])['title']);
    }

    public function test_a_note_is_deleted_with_204(): void
    {
        $id = $this->postJson('/notes', ['slug' => 'gone', 'title' => 'Gone', 'tags' => ['tmp']])->json()['id'];

        $this->delete('/notes/' . $id)->assertNoContent()->assertEmptyBody();

        self::assertSame(0, $this->rows('notes'));
        self::assertSame(0, $this->rows('note_tags'));
    }

    public function test_a_missing_note_is_404_for_read_update_and_delete(): void
    {
        $this->get('/notes/999')->assertNotFound();
        $this->put('/notes/999', ['title' => 'x'])->assertNotFound();
        $this->delete('/notes/999')->assertNotFound();
    }

    public function test_a_missing_title_is_rejected_before_any_write(): void
    {
        $this->postJson('/notes', ['slug' => 'x'])->assertInvalid(['title']);

        self::assertSame(0, $this->rows('notes'));
    }

    /**
     * The benefit of the transaction: the note row IS inserted, then the second
     * tag breaks SQLite's CHECK. Without the rollback a note with half its tags
     * would be left behind; with it, SQLite has neither.
     */
    public function test_a_failed_write_rolls_the_whole_note_back(): void
    {
        $this->postJson('/notes', [
            'slug'  => 'doomed',
            'title' => 'Doomed',
            'tags'  => ['ok', str_repeat('x', 21)],
        ])->assertUnprocessable()->assertErrorCode('service.notes');

        self::assertSame(0, $this->rows('notes'));
        self::assertSame(0, $this->rows('note_tags'));
        self::assertFalse($this->sqlite->inTransaction(), 'the transaction was left open');
    }

    public function test_a_duplicate_slug_is_refused_by_the_database(): void
    {
        $this->postJson('/notes', ['slug' => 'same', 'title' => 'One'])->assertCreated();
        $this->postJson('/notes', ['slug' => 'same', 'title' => 'Two'])->assertUnprocessable();

        self::assertSame(1, $this->rows('notes'));
    }

    /** PUT by slug is idempotent: the first call inserts, every later one updates. */
    public function test_upsert_by_slug_inserts_then_updates_one_row(): void
    {
        $this->put('/notes/by-slug/readme', ['title' => 'v1'])->assertOk()->assertJsonFragment(['title' => 'v1']);
        $this->put('/notes/by-slug/readme', ['title' => 'v2'])->assertOk()->assertJsonFragment(['title' => 'v2']);

        self::assertSame(1, $this->rows('notes'));
        self::assertSame('v2', $this->sqlite->queryOne("SELECT title FROM notes WHERE slug = 'readme'")['title']);
    }

    private function rows(string $table): int
    {
        return (int) $this->sqlite->queryOne("SELECT COUNT(*) AS n FROM {$table}")['n'];
    }
}
