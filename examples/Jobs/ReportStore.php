<?php

declare(strict_types=1);

namespace Examples\Jobs;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

/** Where the jobs leave their results. Bound in Provider::register(). */
final class ReportStore
{
    public function __construct(private readonly DatabasePort $db)
    {
        // First use of a fresh database creates the table (safe every time).
        $this->db->execute(
            'CREATE TABLE IF NOT EXISTS reports (
                id     INTEGER PRIMARY KEY AUTOINCREMENT,
                name   TEXT NOT NULL,
                status TEXT NOT NULL,
                detail TEXT NOT NULL DEFAULT \'\'
            )'
        );
    }

    public function record(string $name, string $status, string $detail = ''): void
    {
        $this->db->execute(
            'INSERT INTO reports (name, status, detail) VALUES (:name, :status, :detail)',
            ['name' => $name, 'status' => $status, 'detail' => $detail],
        );
    }

    /** @return list<array<string, mixed>> */
    public function all(): array
    {
        return $this->db->query('SELECT name, status, detail FROM reports ORDER BY id');
    }
}
