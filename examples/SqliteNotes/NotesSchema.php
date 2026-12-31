<?php

declare(strict_types=1);

namespace Examples\SqliteNotes;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

/**
 * The two tables this example needs, written through the same DatabasePort the
 * module uses. IF NOT EXISTS makes it safe to call on every request, which is how
 * the served app creates var/app.sqlite's tables on first use. A real
 * application would ship these as migrations (see the Migrations example).
 */
final class NotesSchema
{
    public static function install(DatabasePort $db): void
    {
        $db->execute(
            'CREATE TABLE IF NOT EXISTS notes (
                id    INTEGER PRIMARY KEY AUTOINCREMENT,
                slug  TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                body  TEXT NOT NULL DEFAULT \'\'
            )'
        );

        // The CHECK is what lets the test break a write on purpose: a tag over
        // 20 characters is refused by SQLite itself, half-way through a create.
        $db->execute(
            'CREATE TABLE IF NOT EXISTS note_tags (
                note_id INTEGER NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                tag     TEXT NOT NULL CHECK (length(tag) <= 20)
            )'
        );
    }
}
