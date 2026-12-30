<?php

declare(strict_types=1);

/**
 * The application: the invoices module behind two security layers, on a real
 * SQLite file (var/app.sqlite). Returns the built Kernel; app/public/index.php serves it.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Identity;
use Examples\SecurityGateway\{ApiKeyLayer, Provider, RequireRoleLayer};
use Examples\Support\ExampleApp;
use Project\Infrastructure\PdoDatabase;

$root = dirname(__DIR__, 2);

return ExampleApp::build(
    root:    $root,
    modules: [Provider::class],
    ports:   [
        // The default SQLite file, plus a demo table with one invoice per
        // tenant, created on first use so a fresh checkout answers at once.
        DatabasePort::class => static function () use ($root): PdoDatabase {
            $db = new PdoDatabase('sqlite:' . str_replace('\\', '/', $root) . '/var/app.sqlite');
            $db->execute('CREATE TABLE IF NOT EXISTS invoices (id INTEGER PRIMARY KEY, tenant_id TEXT NOT NULL, number TEXT NOT NULL)');
            $db->execute("INSERT OR IGNORE INTO invoices (id, tenant_id, number) VALUES (1, 'acme', 'INV-ACME-001'), (2, 'globex', 'INV-GLOBEX-001')");

            return $db;
        },
    ],
    security: [
        // DEMO KEYS ONLY. A real project loads keys (hashed) from its own store.
        new ApiKeyLayer([
            'demo-key-acme-alice' => Identity::asUser('alice', 'acme', ['user']),
            'demo-key-acme-admin' => Identity::asUser('root', 'acme', ['user', 'admin']),
            'demo-key-globex-bob' => Identity::asUser('bob', 'globex', ['user']),
        ]),
        new RequireRoleLayer('/invoices/admin', 'admin'),
    ],
);
