<?php

declare(strict_types=1);

namespace Examples\Daemons;

use AlfacodeTeam\PhpServicePlatform\Kernel\Daemon\{ConfigRenderer, DaemonPaths, DaemonResult, DaemonSpec, Platform, ServiceUnit};
use AlfacodeTeam\PhpServicePlatform\Kernel\Daemon\Exceptions\DaemonException;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};

/**
 * Shows, over HTTP, what `hkm cli daemon:install` would do for this module's
 * sidecar — without downloading or installing anything.
 *
 * The platform is always NAMED (?os=linux&arch=x86_64), never detected:
 * Platform::current() refuses Windows, and a preview should work everywhere.
 */
final class DaemonController
{
    /** GET /daemon/spec?os=linux&arch=x86_64 — the pinned download for one platform. */
    public function spec(Request $request): Response
    {
        try {
            $spec     = self::declared();
            $platform = self::platform($request);

            return Response::json([
                'daemon'   => $spec->name . ' ' . $spec->version,
                'why'      => $spec->why,
                'platform' => $platform->key(),
                'pinned'   => $spec->supports($platform),
                'url'      => $spec->urlFor($platform),
                'member'   => $spec->memberFor($platform),
                'sha256'   => $spec->digestFor($platform),   // refuses an unpinned platform
            ]);
        } catch (DaemonException $e) {
            return Response::json(['refused' => $e->getMessage()], 422);
        }
    }

    /** GET /daemon/unit?os=linux — the systemd unit (or launchd plist for darwin), as text. */
    public function unit(Request $request): Response
    {
        try {
            return Response::text(ServiceUnit::render(self::preview(self::platform($request)), (string) $request->query('user', '')));
        } catch (DaemonException $e) {
            return Response::json(['refused' => $e->getMessage()], 422);
        }
    }

    /** GET /daemon/config?port=5222 — the rendered config; every {token} must resolve. */
    public function config(Request $request): Response
    {
        $result = self::preview(Platform::of('Linux', 'x86_64'));
        $tokens = $result->tokens;

        $port = (string) $request->query('port', '');
        if ($port !== '') {
            $tokens['port'] = $port;
        }

        try {
            return Response::text(ConfigRenderer::render((string) file_get_contents(__DIR__ . '/daemon/relay.conf'), $tokens, 'relay.conf'));
        } catch (DaemonException $e) {
            return Response::json(['refused' => $e->getMessage()], 422);
        }
    }

    public static function declared(): DaemonSpec
    {
        /** @var array<string, mixed> $manifest */
        $manifest = json_decode((string) file_get_contents(__DIR__ . '/module.json'), true, 512, JSON_THROW_ON_ERROR);

        return DaemonSpec::fromManifest($manifest, 'relay') ?? throw new \LogicException('module.json has no daemon block');
    }

    /**
     * What an install WOULD produce, built without installing: the paths are
     * computed, nothing is written. The tokens mirror the installer's own
     * (spec defaults under the kernel's path tokens); the secret is a placeholder.
     */
    public static function preview(Platform $platform, string $projectRoot = '/srv/clinic'): DaemonResult
    {
        $spec  = self::declared();
        $paths = DaemonPaths::for($projectRoot, $spec, $platform->supervisor());

        return new DaemonResult(
            spec:            $spec,
            platform:        $platform,
            paths:           $paths,
            tokens:          array_merge($spec->defaults, [
                'name'    => $spec->name,
                'version' => $spec->version,
                'os'      => $platform->os,
                'arch'    => $platform->arch,
                'dir'     => $paths->dir,
                'binary'  => $paths->binary,
                'config'  => $paths->config,
                'logfile' => $paths->logFile,
                'pidfile' => $paths->pidFile,
                'store'   => $paths->storeDir,
                'secret'  => '(generated at install)',
                'project' => basename($projectRoot),
                'root'    => $projectRoot,
            ]),
            binaryInstalled: false,
            configWritten:   null,
            notes:           ['preview only: nothing was downloaded or written'],
        );
    }

    private static function platform(Request $request): Platform
    {
        $os = (string) $request->query('os', 'linux');

        return Platform::of($os, (string) $request->query('arch', $os === 'darwin' ? 'arm64' : 'x86_64'));
    }
}
