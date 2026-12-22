<?php

declare(strict_types=1);

require_once __DIR__ . '/../bootstrap/kernel-autoload.php';
hkm_require_kernel_autoload();

/**
 * =============================================================================
 *  OpenSwoole HTTP ENTRY POINT  (app/swoole/index.php)
 * =============================================================================
 *
 * A high-performance ALTERNATIVE to app/public/index.php. Instead of PHP-FPM
 * booting the framework fresh on every request, OpenSwoole boots the kernel ONCE
 * per long-lived worker process and keeps it resident in memory — so subsequent
 * requests skip all bootstrap cost. Use this for throughput-sensitive
 * deployments; keep app/public/index.php for simple PHP-FPM/Apache hosting.
 *
 * Run it directly (it IS the server — there is no external web server in front
 * unless you add a reverse proxy):
 *
 * Boots the kernel ONCE per worker process, then routes every HTTP request
 * through the kernel's HttpPipeline:
 *
 *     Swoole request → Request value object → $kernel->http()->handle($request)
 *                    → Response → Swoole response → $kernel->requestTeardown()
 *
 * OpenSwoole memory-safety contract
 * ---------------------------------
 *   - The kernel is built per worker in `workerStart` and stored on the worker.
 *     CoreContainer is frozen after build() (writes throw), so cross-request
 *     mutation is impossible.
 *   - A fresh ModuleContainer is created per request inside the pipeline's
 *     LoadStage and discarded when the request finishes.
 *   - PHP superglobals are NEVER read — every input comes from the Swoole
 *     request object.
 *   - `enable_coroutine` defaults to FALSE: requests run sequentially per worker
 *     and concurrency comes from multiple workers. Set SWOOLE_COROUTINE=true only
 *     after verifying the whole request path is coroutine-safe.
 *   - AND `enable_coroutine` ALONE CHANGES NO THROUGHPUT. It runs the request
 *     inside a coroutine; it does NOT make a blocking call yield. Measured on a
 *     route that sleeps 50 ms, 4 workers: 76 req/s with coroutines off, 71-76
 *     with `enable_coroutine=true`, and 3,653 at concurrency 200 once
 *     SWOOLE_HOOK_FLAGS turns the runtime hooks on — with p50 unchanged at
 *     52 ms, because nothing queues any more. The hooks are what buy the
 *     concurrency; see SWOOLE_HOOK_FLAGS below for the price of using them.
 *
 * Usage
 * -----
 *   php app/swoole/index.php
 *   # config comes from .env; real env vars still override (they win in env()):
 *   SWOOLE_PORT=9502 HKM_WORKERS=8 php app/swoole/index.php
 *
 * Configuration (read from .env via the env() helper; OS env overrides .env)
 * --------------------------------------------------------------------------
 *   SWOOLE_HOST        127.0.0.1   Listen host (keep internal; front with a gateway)
 *   SWOOLE_PORT        9502        Listen port
 *   HKM_WORKERS        cpu_count   Worker process count
 *   HKM_ENV            production  production | development
 *   SWOOLE_COROUTINE   false       Run each request in a coroutine (advanced)
 *   SWOOLE_HOOK_FLAGS  0           Swoole runtime hook mask, e.g. 2147483647
 *                                  (SWOOLE_HOOK_ALL). 0 = no hooks. Requires
 *                                  SWOOLE_COROUTINE=true to mean anything
 *   SWOOLE_DISPATCH_MODE unset     Swoole's worker dispatch mode (see below)
 *   SWOOLE_MAX_REQUEST 0           Recycle worker after N requests (0 = never)
 *   SWOOLE_DAEMONIZE   false       Run the server in the background
 *
 * Native Windows
 * --------------
 * Swoole's Windows build (6.x, on IOCP) has no multi-process Swoole\Http\Server:
 * there is no fork() to make workers with. It does have the coroutine server,
 * Swoole\Coroutine\Http\Server, and this file uses it whenever the classic one
 * is missing. That is ONE process: the kernel is booted once, HKM_WORKERS,
 * SWOOLE_DISPATCH_MODE, SWOOLE_MAX_REQUEST and SWOOLE_DAEMONIZE do not apply,
 * and requests run one at a time, the same as a single worker with
 * SWOOLE_COROUTINE=false. SWOOLE_COROUTINE=true lets them overlap (and
 * SWOOLE_HOOK_FLAGS then makes blocking calls yield), under the same
 * coroutine-safety rules as above. Stop it with Ctrl+C.
 */

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\Request;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\UploadedFile;
use AlfacodeTeam\PhpServicePlatform\Kernel\Kernel;
use Project\Bootstrap\EntryHelpers;
use Project\Bootstrap\Environment\LoadEnvironment;
use OpenSwoole\Http\Request as SwooleRequest;
use OpenSwoole\Http\Response as SwooleResponse;
use OpenSwoole\Http\Server as SwooleServer;


// ── 0. Swoole presence guard ─────────────────────────────────────────────────
// `openswoole` and `swoole` are forks of one another: same API, different
// namespace (`OpenSwoole\…` vs `Swoole\…`) and separate version lines. This file
// is written against the OpenSwoole names, so when the machine has mainline
// Swoole instead, alias its classes onto them — the three used here are the
// whole surface. Without this the server refuses to start on a machine whose
// `hkm doctor` reported a usable Swoole.
//
// Request and Response are aliased on their own: Swoole's native Windows build
// has them (the coroutine server hands them to the handler) but not the classic
// Http\Server.
if (!class_exists(SwooleRequest::class) && class_exists('Swoole\Http\Request')) {
    class_alias('Swoole\Http\Request', SwooleRequest::class);
    class_alias('Swoole\Http\Response', SwooleResponse::class);
}
if (!class_exists(SwooleServer::class) && class_exists('Swoole\Http\Server')) {
    class_alias('Swoole\Http\Server', SwooleServer::class);
}

// No classic server but a coroutine one: Swoole on native Windows. See
// "Native Windows" above; runCoroutineServer() at the end of this file.
$coroutineServerOnly = !class_exists(SwooleServer::class)
    && class_exists('Swoole\Coroutine\Http\Server') && class_exists(SwooleRequest::class);

if (!class_exists(SwooleServer::class) && !$coroutineServerOnly) {
    fwrite(STDERR, "[{{PROJECT_NAME}}] Neither the `openswoole` nor the `swoole` extension is loaded.\n"
        . "Add `extension=openswoole` (or `extension=swoole`) to php.ini.\n");
    exit(1);
}

// ── 1. Server configuration (from .env) ──────────────────────────────────────
// Load the base .env in the MASTER process so the server's own settings can come
// from .env. Read via the env() helper (the canonical reader: $_ENV/$_SERVER
// first, then real OS env) — never getenv(), which does not see .env values.
// Workers reload .env in workerStart for their per-project cascade + kernel.
$rootPath = dirname(__DIR__, 2);
LoadEnvironment::load($rootPath);

$host = (string) (env('SWOOLE_HOST') ?: '127.0.0.1');
$port = (int) (env('SWOOLE_PORT') ?: 9502);
$workers = (int) (env('HKM_WORKERS') ?: (function_exists('swoole_cpu_num') ? swoole_cpu_num() : 4));
$env = (string) (env('HKM_ENV') ?: 'production');
$coroutine = filter_var(env('SWOOLE_COROUTINE') ?: 'false', FILTER_VALIDATE_BOOLEAN);

// Trusted proxies (opt-in). Behind nginx / a load balancer / a CDN the TCP
// peer is the proxy, so Request::ip() returns the proxy's address for every
// client — rate limits and audit trails then see one user. List the proxies in
// TRUSTED_PROXIES (comma-separated IPs/CIDRs, or PRIVATE_SUBNETS — REMOTE_ADDR
// does not work here: it is resolved once, from a $_SERVER with no peer), and
// X-Forwarded-For/-Proto/-Port are honoured FROM THEM ONLY. Empty = trust
// nobody: a forged X-Forwarded-For is ignored. Prefer the proxies' real
// addresses: PRIVATE_SUBNETS is wider than RFC 1918 (it includes carrier-grade
// NAT 100.64.0.0/10 and reserved ranges).
$trustedProxies = trim((string) (env('TRUSTED_PROXIES') ?: ''));
if ($trustedProxies !== '') {
    Request::setTrustedProxies(
        array_values(array_filter(array_map('trim', explode(',', $trustedProxies)))),
        Request::HEADER_X_FORWARDED_FOR | Request::HEADER_X_FORWARDED_PROTO | Request::HEADER_X_FORWARDED_PORT,
    );
}

// Both default to "not set", so an untouched project behaves exactly as before.
$dispatchMode = (int) (env('SWOOLE_DISPATCH_MODE') ?: 0);
$hookFlags = (int) (env('SWOOLE_HOOK_FLAGS') ?: 0);

if ($coroutineServerOnly) {
    runCoroutineServer($host, $port, $env, $rootPath, $coroutine, $hookFlags);
    exit(0);
}

$server = new SwooleServer($host, $port);
$server->set([
    'worker_num' => $workers,
    'enable_coroutine' => $coroutine,

    // Request -> worker assignment. Swoole's DEFAULT is 2: a connection is
    // pinned to a worker by hashing its fd, for the whole life of that
    // connection. Behind a reverse proxy — which holds a small pool of
    // long-lived upstream connections — that leaves workers idle while others
    // queue. Measured with 4 keepalive connections against 4 workers: they
    // landed on TWO of them, and the server reached half its ceiling (38 of
    // 78 req/s). Mode 3 hands each request to an IDLE worker instead: same
    // test, 57 req/s, and the ceiling reached at concurrency 8 rather than 20.
    //
    // Left UNSET here because mode 2 is the only mode that guarantees one
    // connection is always served by one worker, which anything keeping
    // per-connection state in the worker (a WebSocket session) depends on.
    // A plain request/response HTTP server does not, and wants 3.
    ...($dispatchMode > 0 ? ['dispatch_mode' => $dispatchMode] : []),

    // Runtime coroutine hooks. Without them `enable_coroutine` is cosmetic for
    // any route that blocks: sleep(), a PDO query, a file read and an outbound
    // socket all still hold the whole worker. With SWOOLE_HOOK_ALL
    // (2147483647) a sleeping route went from 76 to 3,653 req/s at
    // concurrency 200 on 4 workers, p50 unchanged.
    //
    // It is OFF by default because it rewrites what every blocking call in the
    // process does, including inside vendor code that never expected to yield:
    //   - hooks cover SOCKET I/O. SQLite is in-process file I/O and is NOT
    //     helped, so a SQLite app sees none of that gain.
    //   - a shared handle (one PDO connection, one Redis client) must not be
    //     used from two coroutines at once. Per-coroutine or pooled, or the
    //     protocol desynchronises and one request reads another's reply.
    //   - anything static or process-global becomes concurrently reachable
    //     mid-request, not just between requests.
    // Turn it on deliberately, per application, after reading the request path.
    ...($hookFlags > 0 ? ['hook_flags' => $hookFlags] : []),
    'max_request' => (int) (env('SWOOLE_MAX_REQUEST') ?: 0),
    'reload_async' => true,
    'max_wait_time' => 60,
    'open_tcp_nodelay' => true,
    'socket_buffer_size' => 8 * 1024 * 1024,
    'buffer_output_size' => 32 * 1024 * 1024,
    'daemonize' => filter_var(env('SWOOLE_DAEMONIZE') ?: 'false', FILTER_VALIDATE_BOOLEAN),
]);

// ── 2. WorkerStart — build the kernel ONCE per worker ────────────────────────
// NOTE: We boot the kernel of the *env-selected* project here. Per-request domain
// resolution attaches a DomainContext attribute to the Request so modules can react
// to the actual host the client hit (admin vs api vs project face) without needing
// a separate kernel per host. If you need a hard per-host kernel split, run a
// dedicated worker pool per project (e.g. one server.php instance per HKM_PROJECT).
//
// Per-worker kernel, captured by reference across the worker/request closures.
// OpenSwoole forks each worker before these closures run, so every worker owns
// its own copy — no cross-worker sharing. Avoids a dynamic property on the
// Server object (deprecated in PHP 8.4, fatal in PHP 9).
/** @var Kernel|null $kernel */
$kernel = null;

$server->on('workerStart', static function (SwooleServer $server, int $workerId) use ($rootPath, &$kernel): void {

    $kernel = require $rootPath . '/app/bootstrap/app.php';
    error_log("[{{PROJECT_NAME}}] Worker #{$workerId} ready (project={{PROJECT_NAME}})");
});

// ── 3. WorkerStop — release the worker's kernel ──────────────────────────────
$server->on('workerStop', static function (SwooleServer $server, int $workerId) use (&$kernel): void {
    $kernel = null;
    error_log("[{{PROJECT_NAME}}] Worker #{$workerId} stopped");
});

// ── 4. Request handler — route through the kernel HttpPipeline ────────────────
$server->on('request', static function (SwooleRequest $req, SwooleResponse $res) use ($env, $rootPath, &$kernel): void {
    serveRequest($req, $res, $kernel, $env, $rootPath);
});

$server->on('shutdown', static function (): void {
    echo "[{{PROJECT_NAME}}] Server shutting down\n";
});

/**
 * One request through the kernel's HttpPipeline, answered on $res. Shared by the
 * multi-process server and the coroutine one, so the two cannot drift apart.
 */
function serveRequest(SwooleRequest $req, SwooleResponse $res, ?Kernel $kernel, string $env, string $rootPath): void
{
    try {
        if ($kernel === null) {
            throw new \RuntimeException('the kernel is not booted');
        }
        $request = buildRequest($req);

        // Per-request domain resolution. Uses a worker-level cache keyed by basePath,
        // so this is a cheap array lookup after the first request in each worker.
        $hostHeader = $req->header['host'] ?? null;
        $domain = EntryHelpers::resolveDomain($rootPath, is_string($hostHeader) ? $hostHeader : null);
        if ($domain !== null) {
            $request = $request
                ->withAttribute('domain', $domain)
                // Face + host come from the VALIDATED host (see the FPM entry point
                // for why the raw Host header must never select a route table).
                ->withAttribute('route_face', $domain->type->value)
                ->withAttribute('route_host', $domain->host);
        }

        $response = $kernel->http()->handle($request);

        $res->status($response->status());
        foreach ($response->headers() as $name => $value) {
            $res->header($name, $value);
        }
        // Cookies are tracked separately from headers (see Response::cookies());
        // emit each as a Set-Cookie line so they survive under OpenSwoole too.
        foreach ($response->cookies() as $cookie) {
            $res->header('Set-Cookie', $cookie);
        }

        if ($response->isFile() && $response->filePath() !== null && is_file($response->filePath())) {
            // Zero-copy file transfer; sendfile() finalises the response itself.
            $res->sendfile($response->filePath());
        } elseif ($response->isStreamed()) {
            // Pipe chunks straight to the socket without buffering the whole body.
            $response->streamTo(static fn(string $chunk): bool => $res->write($chunk));
            $res->end();
        } else {
            $res->end($response->body());
        }
    } catch (\Throwable $e) {
        // The pipeline's ErrorStage normally handles this; this is the last resort.
        $res->status(500);
        $res->header('Content-Type', 'application/json');
        $res->end(json_encode([
            'error' => [
                'code' => 'kernel.unhandled',
                'message' => $env === 'development' ? $e->getMessage() : 'Internal Server Error',
            ],
        ]));
    } finally {
        $kernel?->requestTeardown();
    }
}

/**
 * Swoole's coroutine HTTP server, for a Swoole without the multi-process one
 * (native Windows). One process, one kernel, booted before the first request.
 *
 * Every request already runs in its own coroutine here, and a coroutine yields
 * whenever it writes to its socket (a large body, a stream, a file). So unless
 * SWOOLE_COROUTINE=true, a one-slot channel lets only one request at a time
 * into the kernel: the same guarantee one classic worker with coroutines off
 * gives, that no request sees another's half-finished state.
 */
function runCoroutineServer(string $host, int $port, string $env, string $rootPath, bool $coroutine, int $hookFlags): void
{
    // Coroutine\run() turns on EVERY runtime hook unless told otherwise, which
    // the classic server never does. Hooks stay at SWOOLE_HOOK_FLAGS (default
    // 0, and only with SWOOLE_COROUTINE=true), as they would there. It matters
    // beyond concurrency: on Windows the file hook makes
    // file_put_contents(..., LOCK_EX) fail with "Permission denied", and the
    // kernel writes its compiled manifests that way at boot - so leave
    // SWOOLE_HOOK_FILE out of the mask on Windows.
    \Swoole\Coroutine::set(['hook_flags' => $coroutine ? $hookFlags : 0]);

    \Swoole\Coroutine\run(static function () use ($host, $port, $env, $rootPath, $coroutine): void {
        /** @var Kernel $kernel */
        $kernel = require $rootPath . '/app/bootstrap/app.php';
        $gate = $coroutine ? null : new \Swoole\Coroutine\Channel(1);

        $server = new \Swoole\Coroutine\Http\Server($host, $port);
        $server->handle('/', static function (SwooleRequest $req, SwooleResponse $res) use ($kernel, $env, $rootPath, $gate): void {
            $gate?->push(true);
            try {
                serveRequest($req, $res, $kernel, $env, $rootPath);
            } finally {
                $gate?->pop();
            }
        });

        echo "[{{PROJECT_NAME}}] Swoole coroutine HTTP server (one process; no multi-process server on this platform)"
            . "  http://{$host}:{$port}  env={$env}"
            . "  concurrent=" . ($coroutine ? 'ON' : 'OFF') . "\n";
        // Blocks until the process is stopped (Ctrl+C).
        $server->start();
    });
}

/**
 * Translate an OpenSwoole request into a kernel Request value object.
 * No PHP superglobals are touched.
 */
function buildRequest(SwooleRequest $req): Request
{
    $method = strtoupper((string) ($req->server['request_method'] ?? 'GET'));
    $path = (string) ($req->server['request_uri'] ?? '/');
    $headers = $req->header ?? [];
    $query = $req->get ?? [];
    $rawBody = (string) $req->rawContent();
    $body = $req->post ?? [];

    $contentType = $headers['content-type'] ?? '';
    if ($rawBody !== '' && str_contains($contentType, 'application/json')) {
        $decoded = json_decode($rawBody, true);
        if (is_array($decoded)) {
            $body = $decoded;
        }
    }

    // Map Swoole's $_FILES-shaped uploads into kernel UploadedFile objects built
    // in test mode (their temp files were not created by PHP's multipart handler,
    // so is_uploaded_file() would reject a real-upload wrapper).
    $files = [];
    foreach ($req->files ?? [] as $field => $file) {
        $files[$field] = is_array($file) && isset($file['tmp_name']) && !is_array($file['tmp_name'])
            ? UploadedFile::fromSwoole($file)
            : $file;
    }

    return Request::build(
        method: $method,
        path: $path,
        headers: $headers,
        query: $query,
        body: $body,
        rawBody: $rawBody,
        cookies: $req->cookie ?? [],
        files: $files,
        // The TCP peer. Without it Request::ip() is null under OpenSwoole, so
        // nothing request-scoped (audit trail, client.ip) knows who called.
        server: ['REMOTE_ADDR' => (string) ($req->server['remote_addr'] ?? '')],
    );
}

echo "[{{PROJECT_NAME}}] OpenSwoole HTTP server  http://{$host}:{$port}  env={$env}  workers={$workers}"
    . "  coroutine=" . ($coroutine ? 'ON' : 'OFF') . "\n";

$server->start();
