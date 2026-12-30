<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

/** Creates the example's tables on first use (IF NOT EXISTS: safe every request). */
final class PatientsSchema
{
    public static function install(DatabasePort $db): void
    {
        // The CHECK lets a request break the write on purpose (a name over 40
        // characters), to show what happens to events on rollback.
        $db->execute(
            'CREATE TABLE IF NOT EXISTS patients (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                name       TEXT NOT NULL CHECK (length(name) <= 40),
                discharged INTEGER NOT NULL DEFAULT 0
            )'
        );
        $db->execute(
            'CREATE TABLE IF NOT EXISTS audit_log (
                id      INTEGER PRIMARY KEY AUTOINCREMENT,
                event   TEXT NOT NULL,
                payload TEXT NOT NULL
            )'
        );
    }
}
