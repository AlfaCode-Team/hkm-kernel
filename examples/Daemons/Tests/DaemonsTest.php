<?php

declare(strict_types=1);

namespace Examples\Daemons\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Daemon\{ConfigRenderer, DaemonInstaller, DaemonPaths, DaemonSpec, Platform, Process, ServiceUnit};
use AlfacodeTeam\PhpServicePlatform\Kernel\Daemon\Exceptions\DaemonException;
use Examples\Daemons\{DaemonController, Provider};
use Examples\Support\ExampleTestCase;

/**
 * A module that needs a sidecar daemon DECLARES it — exact version, https
 * URL, a sha256 pinned per platform — and the kernel refuses anything it
 * cannot verify. Only the portable parts are shown: the real extract/install
 * needs POSIX tar and a runnable shebang, so it is not run here.
 *
 * Platforms are always NAMED with Platform::of(); Platform::current() throws
 * on Windows by design.
 */
final class DaemonsTest extends ExampleTestCase
{
    public function test_the_spec_is_read_from_module_json(): void
    {
        $spec = DaemonController::declared();

        self::assertSame('relay-server', $spec->name);
        self::assertSame('2.10.4', $spec->version);
        self::assertSame(['port' => '4222', 'max_payload' => '1MB'], $spec->defaults);
    }

    public function test_url_and_member_are_expanded_per_platform(): void
    {
        $spec  = DaemonController::declared();
        $linux = Platform::of('Linux', 'x86_64');
        $mac   = Platform::of('Darwin', 'arm64');

        self::assertSame('linux-amd64', $linux->key(), 'Go-style names: x86_64 is amd64');
        self::assertSame('https://downloads.example.test/relay/v2.10.4/relay-2.10.4-linux-amd64.tar.gz', $spec->urlFor($linux));
        self::assertSame('relay-2.10.4-darwin-arm64/relay-server', $spec->memberFor($mac));
        self::assertSame('systemd', $linux->supervisor());
        self::assertSame('launchd', $mac->supervisor());
    }

    /** No pinned digest, no download: there is no "unverified" fallback. */
    public function test_an_unpinned_platform_is_refused_before_downloading(): void
    {
        $spec       = DaemonController::declared();
        $intelMac   = Platform::of('Darwin', 'x86_64');
        $downloader = new ScriptedDownloader('irrelevant');

        self::assertFalse($spec->supports($intelMac));

        try {
            (new DaemonInstaller($downloader))->install($this->path(), $spec, $intelMac);
            self::fail('an unpinned platform must be refused');
        } catch (DaemonException $e) {
            self::assertStringContainsString('no pinned checksum for darwin-amd64', $e->getMessage());
        }
        self::assertSame([], $downloader->fetched, 'nothing was downloaded');
    }

    /** Bytes that do not match the pinned sha256 are deleted, never unpacked. */
    public function test_a_tampered_download_is_refused_and_deleted(): void
    {
        // The installer checks for `tar` before it downloads anything.
        if (!Process::exists('tar')) {
            self::markTestSkipped('no `tar` on PATH; the installer refuses before reaching the digest check');
        }

        $spec  = DaemonController::declared();
        $linux = Platform::of('Linux', 'x86_64');

        try {
            (new DaemonInstaller(new ScriptedDownloader('these are not the pinned bytes')))->install($this->path(), $spec, $linux);
            self::fail('a digest mismatch must stop the install');
        } catch (DaemonException $e) {
            self::assertStringContainsString('Refusing to install', $e->getMessage());
        }

        $paths = DaemonPaths::for($this->path(), $spec, 'systemd');
        self::assertFalse($paths->isInstalled());
        self::assertDirectoryDoesNotExist($paths->dir . '/.download');
    }

    /** @return iterable<string, array{array<string, mixed>, string}> */
    public static function badManifests(): iterable
    {
        $base = json_decode((string) file_get_contents(dirname(__DIR__) . '/module.json'), true);

        yield 'a version range'  => [array_replace_recursive($base, ['daemon' => ['version' => '^2.10']]), 'exact version'];
        yield 'plain http'       => [array_replace_recursive($base, ['daemon' => ['url' => 'http://downloads.example.test/x.tar.gz']]), 'must be https'];
        yield 'a short checksum' => [array_replace_recursive($base, ['daemon' => ['platforms' => ['linux-amd64' => 'abc']]]), 'not 64 hex'];
    }

    /** @param array<string, mixed> $manifest */
    #[\PHPUnit\Framework\Attributes\DataProvider('badManifests')]
    public function test_an_unsafe_declaration_is_refused(array $manifest, string $why): void
    {
        $this->expectException(DaemonException::class);
        $this->expectExceptionMessage($why);

        DaemonSpec::fromManifest($manifest, 'relay');
    }

    public function test_config_tokens_are_rendered_and_a_missing_one_is_an_error(): void
    {
        $tokens = DaemonController::preview(Platform::of('Linux', 'x86_64'))->tokens;
        $config = ConfigRenderer::render((string) file_get_contents(dirname(__DIR__) . '/daemon/relay.conf'), $tokens, 'relay.conf');

        self::assertStringContainsString('listen: 127.0.0.1:4222', $config);
        self::assertSame([], ConfigRenderer::tokensIn($config));

        $this->expectException(DaemonException::class);
        ConfigRenderer::render('listen: {host}:{port}', ['port' => '1'], 'relay.conf');
    }

    public function test_argv_is_rendered_one_argument_at_a_time(): void
    {
        $argv = ConfigRenderer::renderArgv(['--config', '{config}'], ['config' => '/srv/My App/relay.conf'], 'args');

        self::assertSame(['--config', '/srv/My App/relay.conf'], $argv, 'a space stays inside its argument');
    }

    public function test_the_systemd_unit(): void
    {
        $unit = ServiceUnit::render(DaemonController::preview(Platform::of('Linux', 'x86_64')), 'hkm');

        self::assertStringContainsString('Description=relay-server 2.10.4 for clinic', $unit);
        self::assertStringContainsString('ExecStart=/srv/clinic/var/daemon/relay-server/bin/relay-server --config /srv/clinic/var/daemon/relay-server/relay.conf', $unit);
        self::assertStringContainsString('ExecReload=/srv/clinic/var/daemon/relay-server/bin/relay-server --signal reload', $unit);
        self::assertStringContainsString('User=hkm', $unit);
        self::assertStringContainsString('RestartSec=2s', $unit);
    }

    public function test_the_launchd_plist(): void
    {
        $plist = ServiceUnit::render(DaemonController::preview(Platform::of('Darwin', 'arm64')));

        self::assertStringContainsString('<string>hkm-relay-server</string>', $plist);
        self::assertStringContainsString('<key>SuccessfulExit</key>', $plist);

        $previous = libxml_use_internal_errors(true);
        self::assertNotFalse(simplexml_load_string($plist), 'valid XML, or launchctl rejects it');
        libxml_use_internal_errors($previous);
    }

    public function test_the_routes(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/daemon/spec?os=linux&arch=aarch64')->assertOk()->assertJsonFragment(['platform' => 'linux-arm64', 'pinned' => true]);
        $this->get('/daemon/spec?os=darwin&arch=x86_64')->assertStatus(422)->assertSee('no pinned checksum');
        $this->get('/daemon/unit?os=linux')->assertOk()->assertSee('[Service]');
        $this->get('/daemon/unit?os=windows')->assertStatus(422)->assertSee('Windows');
        $this->get('/daemon/config?port=5222')->assertOk()->assertSee('listen: 127.0.0.1:5222');
    }
}
