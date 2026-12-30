<?php

declare(strict_types=1);

/**
 * The application: the shop module behind WafLayer, on real local adapters —
 * SQLite for the products, FileCache (var/cache) for strikes and bans, and a
 * file logger (var/waf.log) for what was blocked. Returns the built Kernel.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{DatabasePort, LoggerPort};
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Layers\WafLayer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Security\Waf\WafMode;
use Examples\Support\ExampleApp;
use Examples\Waf\{FileLogger, InternalHeaderRule, Provider};
use Project\Infrastructure\PdoDatabase;

$var = str_replace('\\', '/', dirname(__DIR__, 2)) . '/var';

return ExampleApp::build(
    root:    dirname(__DIR__, 2),
    modules: [Provider::class],
    ports:   [
        // The default SQLite file, plus a demo products table created on first use.
        DatabasePort::class => static function () use ($var): PdoDatabase {
            $db = new PdoDatabase('sqlite:' . $var . '/app.sqlite');
            $db->execute('CREATE TABLE IF NOT EXISTS products (id INTEGER PRIMARY KEY, name TEXT NOT NULL)');
            $db->execute("INSERT OR IGNORE INTO products (id, name) VALUES (1, 'Desk lamp'), (2, 'Office chair')");

            return $db;
        },
        // WafLayer is port-aware: it picks this logger (and the FileCache) up
        // from the bound ports by itself.
        LoggerPort::class => static fn (): FileLogger => new FileLogger($var . '/waf.log'),
    ],
    security: [
        new WafLayer(
            rules: [...WafLayer::defaultRules(), new InternalHeaderRule()],
            // WAF_MODE=monitor: log what would be blocked, block nothing.
            mode: getenv('WAF_MODE') === 'monitor' ? WafMode::Monitor : WafMode::Block,
            // e.g. ['10.0.0.0/8'] for an office or monitoring network. Empty here
            // on purpose: trusting 127.0.0.1 would bypass the WAF for your curl.
            trustedIps: [],
            // 5 attacks within 10 minutes ban the IP for 15 minutes (stored in
            // var/cache). Delete var/cache to lift a ban while experimenting.
            banAfter: 5,
            banWindow: 600,
            banSeconds: 900,
        ),
    ],
);
