<?php

declare(strict_types=1);

namespace Examples\Support;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Kernel;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{CachePort, DatabasePort, QueuePort};
use AlfacodeTeam\PhpServicePlatform\Kernel\Support\Paths;
use Project\Infrastructure\{FileCache, FileQueue, PdoDatabase};

/**
 * Builds and serves one example as a real, runnable project.
 *
 * Every example's app/bootstrap/app.php calls build(); its app/public/index.php
 * calls serve(). The ports are REAL local adapters, kept inside the example's
 * own var/ folder, so `hkm run examples/<Name>` (or `php -S`) needs no database
 * server, no Redis, and nothing installed beyond PHP with pdo_sqlite:
 *
 *   DatabasePort → SQLite file   var/app.sqlite   (opened on first use)
 *   CachePort    → FileCache     var/cache/
 *   QueuePort    → FileQueue     var/queue/
 *
 * An example overrides any of them, or adds more, through $ports.
 */
final class ExampleApp
{
    /**
     * @param string                       $root       the example's folder (holds proj.json)
     * @param list<class-string>           $modules    module Provider classes
     * @param list<array<string, mixed>>   $routes     project routes
     * @param array<class-string, object>  $ports      extra or overriding port bindings
     * @param list<object>|null            $security   gateway layers; null = OpenGate
     * @param (callable(Kernel): Kernel)|null $configure any further builder calls
     */
    public static function build(
        string $root,
        array $modules = [],
        array $routes = [],
        array $ports = [],
        ?array $security = null,
        ?callable $configure = null,
    ): Kernel {
        $root = rtrim(str_replace('\\', '/', $root), '/');
        $var  = $root . '/var';

        foreach (['', '/cache', '/queue', '/cache/manifests'] as $dir) {
            if (!is_dir($var . $dir)) {
                mkdir($var . $dir, 0775, true);
            }
        }

        self::environment();

        Paths::setBase($root);
        Paths::setProject($root);

        $builder = Kernel::configure()
            ->withBasePath($root)
            ->withProjectPath($root)
            ->withPorts([
                // A Closure is built on first use, so a request that never
                // touches the database never opens the file.
                DatabasePort::class => static fn () => new PdoDatabase('sqlite:' . $var . '/app.sqlite'),
                CachePort::class    => static fn () => new FileCache($var . '/cache'),
                QueuePort::class    => static fn () => new FileQueue($var . '/queue'),
                ...$ports,
            ])
            ->withSecurity($security ?? [new OpenGate()]);

        if ($modules !== []) {
            $builder->withModules($modules);
        }
        if ($routes !== []) {
            $builder->withRoutes($routes);
        }
        if ($configure !== null) {
            $builder = $configure($builder);
        }

        return $builder->build();
    }

    /**
     * Development defaults, only where the environment says nothing: recompile
     * manifests on every boot (an example is meant to be edited), and a fixed
     * APP_KEY so signed URLs and CSRF tokens work. A real project sets its own
     * APP_KEY in .env — never ship this one.
     *
     * index.php calls this BEFORE requiring app.php, because app.php builds its
     * security layers as arguments to build(): a layer that reads APP_KEY in
     * its constructor (CsrfTokenLayer) would otherwise read it empty.
     */
    public static function environment(): void
    {
        self::defaultEnv('BOOT_CACHE', '0');
        self::defaultEnv('APP_KEY', 'examples-only-key-never-use-in-production');
    }

    private static function defaultEnv(string $key, string $value): void
    {
        $current = $_ENV[$key] ?? $_SERVER[$key] ?? getenv($key);

        if ($current === false || $current === '') {
            $_ENV[$key] = $_SERVER[$key] = $value;
        }
    }

    /** The front controller's whole job: one real request in, one response out. */
    public static function serve(Kernel $kernel): void
    {
        try {
            $kernel->http()->handle(Request::capture())->send();
        } catch (\Throwable $e) {
            // Only a failure OUTSIDE the pipeline lands here (the pipeline turns
            // its own errors into the JSON envelope). Never echo the message.
            Response::json(['error' => ['code' => 'kernel.unhandled', 'message' => 'Internal Server Error']], 500)->send();
        }
    }
}
