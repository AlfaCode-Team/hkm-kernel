<?php

/*
 * HKM kernel - Windows install helper, run by install.bat and the .msi.
 *
 *   php install-php-check.php          turn on, in php.ini, the extensions the
 *                                      kernel needs, and the optional ones this
 *                                      PHP ships (gd, intl, sodium, opcache)
 *   php install-php-check.php --check  report only: exit 1 if a REQUIRED one is
 *                                      still missing
 *   php install-php-check.php --redis  download php_redis.dll for this exact PHP
 *                                      from PHP's Windows PECL builds and turn it
 *                                      on; never fails the install
 *
 * A PHP zip from windows.php.net runs with NO php.ini, so openssl, curl,
 * mbstring, fileinfo and zip are all off and Composer cannot even download a
 * package. Here php.ini is created from the php.ini-production next to php.exe
 * (or the loaded one is edited, after a backup) and those extensions switched on.
 * A change only takes effect in a new php process, which is why the installers
 * run this three times: enable, then --check, then --redis (which needs the
 * openssl and zip that the first run turned on).
 *
 * swoole / openswoole are not offered: they do not build for native Windows.
 */

declare(strict_types=1);

// Compiled into every Windows build - nothing to enable, only to verify.
const BUILTIN = ['json', 'ctype', 'tokenizer', 'filter', 'pdo'];
// Shipped as ext\php_<name>.dll, off until php.ini says extension=<name>.
// zip: Composer's --prefer-dist needs it to unpack anything on Windows.
const LOADABLE = ['openssl', 'curl', 'mbstring', 'fileinfo', 'zip'];
// The kernel needs at least one PDO driver; these two need no extra client.
const PDO_DRIVERS = ['pdo_mysql', 'pdo_sqlite', 'pdo_pgsql', 'pdo_sqlsrv'];
const DEFAULT_DRIVERS = ['pdo_mysql', 'pdo_sqlite'];
// What `hkm doctor` lists as optional and the official zip ships as a DLL.
// Turned on when the DLL is there; a missing one is a note, not a failure.
const OPTIONAL = ['gd', 'intl', 'sodium'];
// opcache is a Zend extension: `zend_extension=opcache`, not `extension=`.
const OPTIONAL_ZEND = ['opcache'];

const REDIS_INDEX = 'https://downloads.php.net/~windows/pecl/releases/redis/';

$mode = in_array('--check', $argv, true) ? 'check' : (in_array('--redis', $argv, true) ? 'redis' : 'enable');

if ($mode === 'redis') {
    installRedis();
    exit(0);
}

$loaded = loadedExtensions();
$missingBuiltin = array_values(array_diff(BUILTIN, $loaded));
$missingRequired = array_values(array_diff(LOADABLE, $loaded));
if (array_intersect(PDO_DRIVERS, $loaded) === []) {
    $missingRequired = array_merge($missingRequired, DEFAULT_DRIVERS);
}

if ($missingBuiltin !== []) {
    // Not something php.ini can fix: this PHP was built without them.
    fail('this PHP was built without: ' . implode(', ', $missingBuiltin)
        . "\n  Use the official build from https://windows.php.net/download/ instead.");
}

if ($mode === 'check') {
    if ($missingRequired !== []) {
        fail("these extensions are still not loaded: " . implode(', ', $missingRequired) . "\n"
            . '  php.ini: ' . (php_ini_loaded_file() ?: '(none loaded)') . "\n"
            . "  Open it, remove the ';' in front of each extension=<name> line above\n"
            . "  (and set extension_dir to the ext folder next to php.exe), then run install.bat again.");
    }
    echo "      all required extensions are loaded\n";
    $optional = array_merge(OPTIONAL, OPTIONAL_ZEND);
    $on = array_values(array_intersect($optional, $loaded));
    $off = array_values(array_diff($optional, $loaded));
    echo '      optional: ' . ($on ? implode(', ', $on) . ' on' : 'none on')
        . ($off ? '; not available: ' . implode(', ', $off) : '') . "\n";
    exit(0);
}

// ── enable ──────────────────────────────────────────────────────────────────
$extDir = extensionDir();
$wantOptional = array_values(array_filter(
    array_diff(OPTIONAL, $loaded),
    static fn (string $e): bool => is_file($extDir . DIRECTORY_SEPARATOR . 'php_' . $e . '.dll'),
));
$wantZend = array_values(array_filter(
    array_diff(OPTIONAL_ZEND, $loaded),
    static fn (string $e): bool => is_file($extDir . DIRECTORY_SEPARATOR . 'php_' . $e . '.dll'),
));

if ($missingRequired === [] && $wantOptional === [] && $wantZend === []) {
    echo "      every extension this PHP can offer is already on\n";
    exit(0);
}

[$target, $text, $creating] = openIni();
$changes = [];

// extension_dir: absolute, so it does not depend on the current directory.
$configured = (string) ini_get('extension_dir');
if ($creating || !preg_match('/^[ \t]*extension_dir[ \t]*=/mi', $text)) {
    if ($extDir !== $configured || $creating) {
        $line = 'extension_dir = "' . $extDir . '"';
        $count = 0;
        $text = preg_replace('/^[ \t]*;[ \t]*extension_dir[ \t]*=[ \t]*"ext"[ \t]*$/mi', $line, $text, 1, $count);
        if ($count === 0) {
            $text = $line . "\n" . $text;
        }
        $changes[] = $line;
    }
}

$unavailable = [];
foreach ($missingRequired as $ext) {
    if (!is_file($extDir . DIRECTORY_SEPARATOR . 'php_' . $ext . '.dll')) {
        $unavailable[] = $ext;
        continue;
    }
    $text = enableLine($text, 'extension', $ext, $changes);
}
foreach ($wantOptional as $ext) {
    $text = enableLine($text, 'extension', $ext, $changes);
}
foreach ($wantZend as $ext) {
    $text = enableLine($text, 'zend_extension', $ext, $changes);
}

$required = array_diff($unavailable, DEFAULT_DRIVERS);
if ($required !== []) {
    fail('these extensions have no DLL in ' . $extDir . ': ' . implode(', ', $required));
}

writeIni($target, $text, $creating, $changes);
exit(0);

// ── redis ───────────────────────────────────────────────────────────────────

/**
 * Fetch php_redis.dll built for THIS php (version, thread safety, compiler,
 * architecture) from PHP's own Windows PECL builds, and turn it on. Optional,
 * so every failure is a note and the install carries on.
 */
function installRedis(): void
{
    if (in_array('redis', loadedExtensions(), true)) {
        echo "      redis already loaded\n";
        return;
    }
    if (!extension_loaded('openssl') || !extension_loaded('zip')) {
        note('redis skipped: openssl and zip must be on first (run without --redis)');
        return;
    }
    if (getenv('HKM_SKIP_REDIS')) {
        note('redis skipped: HKM_SKIP_REDIS is set');
        return;
    }

    $index = fetch(REDIS_INDEX);
    if ($index === null) {
        note('redis skipped: could not reach ' . REDIS_INDEX);
        return;
    }
    // Stable releases only: the index also lists RCs (6.4.0RC1/).
    preg_match_all('#href="(\d+\.\d+\.\d+)/"#', $index, $m);
    $versions = array_unique($m[1]);
    usort($versions, static fn (string $a, string $b): int => version_compare($b, $a));

    $arch = PHP_INT_SIZE === 8 ? 'x64' : 'x86';
    $ts = PHP_ZTS ? 'ts' : 'nts';
    $phpVer = PHP_MAJOR_VERSION . '.' . PHP_MINOR_VERSION;
    $zip = null;
    $picked = '';
    foreach (array_slice($versions, 0, 4) as $v) {
        foreach (['vs17', 'vs16'] as $vs) {
            $name = "php_redis-$v-$phpVer-$ts-$vs-$arch.zip";
            $zip = fetch(REDIS_INDEX . "$v/$name");
            if ($zip !== null) {
                $picked = $name;
                break 2;
            }
        }
    }
    if ($zip === null) {
        note("redis skipped: no Windows build of php_redis for PHP $phpVer $ts $arch yet");
        return;
    }

    $extDir = extensionDir();
    $dll = $extDir . DIRECTORY_SEPARATOR . 'php_redis.dll';
    $tmp = tempnam(sys_get_temp_dir(), 'hkm-redis');
    file_put_contents($tmp, $zip);
    $za = new ZipArchive();
    $ok = $za->open($tmp) === true && ($bytes = $za->getFromName('php_redis.dll')) !== false
        && @file_put_contents($dll, $bytes) !== false;
    $za->close();
    @unlink($tmp);
    if (!$ok) {
        note("redis skipped: could not unpack php_redis.dll from $picked into $extDir");
        return;
    }

    [$target, $text, $creating] = openIni();
    $changes = [];
    $text = enableLine($text, 'extension', 'redis', $changes);
    writeIni($target, $text, $creating, $changes);

    // A DLL that does not load would make PHP print a warning on EVERY run.
    // Prove it in a fresh process, and take it back out if it fails.
    $check = escapeshellarg(PHP_BINARY) . ' -r ' . escapeshellarg("exit(extension_loaded('redis') ? 0 : 1);");
    exec($check . ' 2>&1', $out, $rc);
    if ($rc !== 0) {
        $text = preg_replace('/^extension=redis[ \t]*$/mi', ';extension=redis', $text);
        @file_put_contents($target, $text);
        @unlink($dll);
        note("redis skipped: $picked does not load in this PHP (" . trim(implode(' ', $out)) . ')');
        return;
    }
    echo "      redis enabled ($picked)\n";
}

function fetch(string $url): ?string
{
    $ctx = stream_context_create(['http' => ['timeout' => 30, 'user_agent' => 'hkm-kernel-installer']]);
    $body = @file_get_contents($url, false, $ctx);
    if ($body === false) {
        return null;
    }
    // file_get_contents follows redirects and returns the error page's body for
    // a 404 only when ignore_errors is set - it is not, so a body means 200.
    return $body;
}

// ── php.ini ─────────────────────────────────────────────────────────────────

/** Extension names as PHP registered them, lower-cased; OPcache as "opcache". */
function loadedExtensions(): array
{
    $names = array_map('strtolower', get_loaded_extensions());
    if (in_array('zend opcache', array_map('strtolower', get_loaded_extensions(true)), true)) {
        $names[] = 'opcache';
    }
    return $names;
}

/**
 * Where the DLLs are: the configured extension_dir when it holds them, else the
 * ext folder beside php.exe (the compiled-in default, C:\php\ext, is only right
 * when PHP happens to live in C:\php).
 */
function extensionDir(): string
{
    $configured = (string) ini_get('extension_dir');
    $extDir = is_dir($configured) && hasDlls($configured)
        ? $configured
        : dirname(PHP_BINARY) . DIRECTORY_SEPARATOR . 'ext';
    if (!hasDlls($extDir)) {
        fail("no php_*.dll extensions found in $extDir\n  Is this a complete PHP install?");
    }
    return $extDir;
}

/** @return array{0: string, 1: string, 2: bool} target path, contents, whether it is new */
function openIni(): array
{
    $ini = php_ini_loaded_file();
    if ($ini !== false) {
        return [$ini, (string) file_get_contents($ini), false];
    }
    $phpDir = dirname(PHP_BINARY);
    $template = null;
    foreach (['php.ini-production', 'php.ini-development'] as $name) {
        if (is_file($phpDir . DIRECTORY_SEPARATOR . $name)) {
            $template = $phpDir . DIRECTORY_SEPARATOR . $name;
            break;
        }
    }
    $target = $phpDir . DIRECTORY_SEPARATOR . 'php.ini';
    echo '      PHP runs without a php.ini - creating ' . $target
        . ($template !== null ? ' from ' . basename($template) : '') . "\n";
    return [$target, $template !== null ? (string) file_get_contents($template) : "[PHP]\n", true];
}

/** Uncomment `;<directive>=<name>`, or append the line when there is none. */
function enableLine(string $text, string $directive, string $ext, array &$changes): string
{
    $name = '"?(?:php_)?' . preg_quote($ext, '/') . '(?:\.dll)?"?';
    $count = 0;
    $text = preg_replace('/^[ \t]*;[ \t]*' . $directive . '[ \t]*=[ \t]*' . $name . '[ \t]*$/mi', $directive . '=' . $ext, $text, 1, $count);
    if ($count === 0 && !preg_match('/^[ \t]*' . $directive . '[ \t]*=[ \t]*' . $name . '[ \t]*$/mi', $text)) {
        $text = rtrim($text) . "\n" . $directive . '=' . $ext . "\n";
    }
    $changes[] = $directive . '=' . $ext;
    return $text;
}

function writeIni(string $target, string $text, bool $creating, array $changes): void
{
    if (!$creating) {
        $backup = $target . '.hkm-backup';
        if (!is_file($backup) && !@copy($target, $backup)) {
            cannotWrite($target, $changes);
        }
    }
    if (@file_put_contents($target, $text) === false) {
        cannotWrite($target, $changes);
    }
    echo '      updated ' . $target . ":\n";
    foreach ($changes as $c) {
        echo '        ' . $c . "\n";
    }
}

function hasDlls(string $dir): bool
{
    return (glob(rtrim($dir, '\\/') . DIRECTORY_SEPARATOR . 'php_*.dll') ?: []) !== [];
}

function cannotWrite(string $target, array $changes): never
{
    fail("cannot write $target (permission denied?).\n"
        . "  Run install.bat from a terminal opened with 'Run as administrator',\n"
        . "  or put these lines in that php.ini yourself:\n    "
        . implode("\n    ", $changes));
}

function note(string $message): void
{
    echo "      note: $message\n";
}

function fail(string $message): never
{
    fwrite(STDERR, "\n  ERROR: $message\n");
    exit(1);
}
