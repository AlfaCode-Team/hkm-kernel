<?php

declare(strict_types=1);

namespace Tests\Unit\Project\Bootstrap;

use PHPUnit\Framework\Attributes\CoversClass;
use PHPUnit\Framework\TestCase;
use Project\Bootstrap\Domain\DomainContext;
use Project\Bootstrap\Domain\DomainType;
use Project\Bootstrap\Environment\LoadEnvironment;

/**
 * Tier 3 of the .env cascade is confined to the application root.
 *
 * DomainResolver matches the request's Host header against the MACHINE-GLOBAL
 * projects registry, which lists every project on the host by absolute path. A
 * Host owned by another project therefore resolves to THAT project's directory,
 * and tier 3 would read its .env — splicing a foreign APP_KEY, DB_* and
 * SESSION_* over ours, chosen by a header the caller controls.
 */
#[CoversClass(LoadEnvironment::class)]
final class EnvProjectConfinementTest extends TestCase
{
    private string $tmp;

    private string $logFile;

    private false|string $previousLogTarget = false;

    /** @var array<string, string> */
    private array $savedEnv = [];

    protected function setUp(): void
    {
        $this->tmp = sys_get_temp_dir() . '/hkm-envconfine-' . bin2hex(random_bytes(6));
        mkdir($this->tmp, 0775, true);

        // The refusal is reported with error_log(), which is NOT the output
        // buffer: under the CLI SAPI with no `error_log` ini set it goes to
        // stderr, so expectOutputRegex() can never see it and
        // beStrictAboutOutputDuringTests can never object to it. PHPUnit 13.2
        // happened to sweep it into the buffer anyway; 13.5 moved error_log()
        // onto its own capture (ErrorLogCapture), whose only assertion is "it
        // was called" — no content, which is the part that matters here.
        //
        // So this test owns the capture: point the ini at a file per test and
        // read it back. That asserts the message itself, asserts its ABSENCE
        // in the two legitimate layouts, and does not move again when PHPUnit
        // changes its mind about buffering.
        $this->logFile           = $this->tmp . '/error.log';
        $this->previousLogTarget = ini_set('error_log', $this->logFile);

        foreach (['APP_KEY', 'DB_NAME', 'MARKER'] as $key) {
            if (isset($_ENV[$key])) {
                $this->savedEnv[$key] = (string) $_ENV[$key];
            }
            unset($_ENV[$key], $_SERVER[$key]);
        }

        LoadEnvironment::reset();
    }

    protected function tearDown(): void
    {
        foreach (['APP_KEY', 'DB_NAME', 'MARKER'] as $key) {
            unset($_ENV[$key], $_SERVER[$key]);
        }
        foreach ($this->savedEnv as $key => $value) {
            $_ENV[$key] = $value;
        }

        LoadEnvironment::reset();

        if ($this->previousLogTarget !== false) {
            ini_set('error_log', $this->previousLogTarget);
            $this->previousLogTarget = false;
        }

        $this->deleteTree($this->tmp);
    }

    /**
     * Load the environment with error_log() pointed at this test's file.
     *
     * Set HERE, not only in setUp(): PHPUnit starts its own error_log capture
     * (ErrorLogCapture) after setUp() and before the test body, and that
     * replaces the ini. On Linux the capture switches itself off — PHP unlinks
     * tmpfile() at once, so its path is not writable — which is why setUp()
     * alone passed there. On Windows the temp file cannot be unlinked while
     * open, the capture stays on, and the warning went to PHPUnit instead.
     */
    private function load(string $root, DomainContext $domain): void
    {
        ini_set('error_log', $this->logFile);
        LoadEnvironment::load($root, $domain);
    }

    /** Everything error_log() wrote during this test; '' when it was never called. */
    private function warnings(): string
    {
        return is_file($this->logFile) ? (string) file_get_contents($this->logFile) : '';
    }

    public function test_a_foreign_projects_env_is_not_loaded(): void
    {
        // Our application.
        $root = $this->tmp . '/ours';
        mkdir($root, 0775, true);
        file_put_contents($root . '/.env', "APP_KEY=ours\nMARKER=ours\n");

        // A completely separate application on the same machine, which the
        // global registry happens to map the attacker-supplied Host to.
        $foreign = $this->tmp . '/theirs';
        mkdir($foreign, 0775, true);
        file_put_contents($foreign . '/.env', "APP_KEY=THEIRS\nDB_NAME=their_db\n");

        $this->load($root, new DomainContext(
            name:        'theirs',
            projectPath: $foreign,
            type:        DomainType::Project,
            host:        'theirs.local',
        ));

        self::assertSame('ours', $_ENV['APP_KEY'] ?? null, 'a foreign APP_KEY must never win');
        self::assertSame('ours', $_ENV['MARKER'] ?? null);
        self::assertArrayNotHasKey('DB_NAME', $_ENV, 'no foreign key may leak in at all');

        // Refusing must be LOUD: a misconfigured registry is an operational
        // problem, and silence looks exactly like "the override did nothing".
        self::assertMatchesRegularExpression(
            '/theirs\.local.*was NOT loaded/s',
            $this->warnings(),
            'the refusal must name the host it refused',
        );
    }

    public function test_a_nested_project_under_the_root_still_loads(): void
    {
        // The non-flat layout, where tier 3 is exactly the point: the project
        // lives at <root>/projects/<name> and its .env must still be read.
        $root = $this->tmp . '/workspace';
        mkdir($root . '/projects/admin', 0775, true);
        file_put_contents($root . '/.env', "APP_KEY=base\nMARKER=base\n");
        file_put_contents($root . '/projects/admin/.env', "MARKER=admin\n");

        $this->load($root, new DomainContext(
            name:        'admin',
            projectPath: $root . '/projects/admin',
            type:        DomainType::Admin,
            host:        'admin.local',
        ));

        self::assertSame('base', $_ENV['APP_KEY'] ?? null);
        self::assertSame('admin', $_ENV['MARKER'] ?? null, 'the nested project override must apply');
        self::assertSame('', $this->warnings(), 'the legitimate nested layout must not be warned about');
    }

    public function test_a_sibling_sharing_a_name_prefix_is_outside(): void
    {
        // /srv/app-backup must not count as inside /srv/app. Without the
        // separator on the prefix test, a plain str_starts_with says it does.
        $root = $this->tmp . '/app';
        mkdir($root, 0775, true);
        file_put_contents($root . '/.env', "MARKER=app\n");

        $sibling = $this->tmp . '/app-backup';
        mkdir($sibling, 0775, true);
        file_put_contents($sibling . '/.env', "MARKER=backup\n");

        $this->load($root, new DomainContext(
            name:        'backup',
            projectPath: $sibling,
            type:        DomainType::Project,
            host:        'backup.local',
        ));

        self::assertSame('app', $_ENV['MARKER'] ?? null);
        self::assertStringContainsString('was NOT loaded', $this->warnings());
    }

    public function test_the_flat_layout_loads_its_own_project_env_once(): void
    {
        // Flat: root IS the project. Tier 1 and tier 3 name the same file; the
        // guard must not turn that into a refusal.
        $root = $this->tmp . '/flat';
        mkdir($root, 0775, true);
        file_put_contents($root . '/.env', "MARKER=flat\n");

        $this->load($root, new DomainContext(
            name:        'flat',
            projectPath: $root,
            type:        DomainType::Project,
            host:        'flat.local',
        ));

        self::assertSame('flat', $_ENV['MARKER'] ?? null);
        // The flat layout is the normal case and must stay silent.
        self::assertSame('', $this->warnings(), 'the flat layout must not be warned about');
    }

    private function deleteTree(string $dir): void
    {
        if (!is_dir($dir)) {
            return;
        }

        $items = new \RecursiveIteratorIterator(
            new \RecursiveDirectoryIterator($dir, \FilesystemIterator::SKIP_DOTS),
            \RecursiveIteratorIterator::CHILD_FIRST,
        );

        foreach ($items as $item) {
            $item->isDir() ? rmdir($item->getPathname()) : unlink($item->getPathname());
        }

        rmdir($dir);
    }
}
