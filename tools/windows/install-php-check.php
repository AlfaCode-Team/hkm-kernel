<?php

/*
 * HKM kernel - Windows install helper, run by install.bat.
 *
 *   php install-php-check.php          turn on, in php.ini, the extensions the
 *                                      kernel needs that this PHP has not loaded
 *   php install-php-check.php --check  report only: exit 1 if any is still missing
 *
 * A PHP zip from windows.php.net runs with NO php.ini, so openssl, curl,
 * mbstring, fileinfo and zip are all off and Composer cannot even download a
 * package. Here php.ini is created from the php.ini-production next to php.exe
 * (or the loaded one is edited, after a backup) and those extensions switched on.
 * A change only takes effect in a new php process: install.bat runs --check
 * afterwards for that reason.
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

$checkOnly = in_array('--check', $argv, true);

$loaded = array_map('strtolower', get_loaded_extensions());
$missingBuiltin = array_values(array_diff(BUILTIN, $loaded));
$toEnable = array_values(array_diff(LOADABLE, $loaded));
if (array_intersect(PDO_DRIVERS, $loaded) === []) {
    $toEnable = array_merge($toEnable, DEFAULT_DRIVERS);
}

if ($missingBuiltin === [] && $toEnable === []) {
    echo "      all required extensions are loaded\n";
    exit(0);
}

$ini = php_ini_loaded_file();

if ($missingBuiltin !== []) {
    // Not something php.ini can fix: this PHP was built without them.
    fail('this PHP was built without: ' . implode(', ', $missingBuiltin)
        . "\n  Use the official build from https://windows.php.net/download/ instead.");
}

if ($checkOnly) {
    fail("these extensions are still not loaded: " . implode(', ', $toEnable) . "\n"
        . '  php.ini: ' . ($ini ?: '(none loaded)') . "\n"
        . "  Open it, remove the ';' in front of each extension=<name> line above\n"
        . "  (and set extension_dir to the ext folder next to php.exe), then run install.bat again.");
}

$phpDir = dirname(PHP_BINARY);

// Where the DLLs are: the configured extension_dir when it holds them, else
// the ext folder beside php.exe (the compiled-in default, C:\php\ext, is only
// right when PHP happens to live in C:\php).
$configured = (string) ini_get('extension_dir');
$extDir = is_dir($configured) && hasDlls($configured) ? $configured : $phpDir . DIRECTORY_SEPARATOR . 'ext';
if (!hasDlls($extDir)) {
    fail("no php_*.dll extensions found in $extDir\n  Is this a complete PHP install?");
}

if ($ini === false) {
    $template = null;
    foreach (['php.ini-production', 'php.ini-development'] as $name) {
        if (is_file($phpDir . DIRECTORY_SEPARATOR . $name)) {
            $template = $phpDir . DIRECTORY_SEPARATOR . $name;
            break;
        }
    }
    $target = $phpDir . DIRECTORY_SEPARATOR . 'php.ini';
    $text = $template !== null ? (string) file_get_contents($template) : "[PHP]\n";
    echo '      PHP runs without a php.ini - creating ' . $target
        . ($template !== null ? ' from ' . basename($template) : '') . "\n";
    $creating = true;
} else {
    $target = $ini;
    $text = (string) file_get_contents($ini);
    $creating = false;
}

$changes = [];

// extension_dir: absolute, so it does not depend on the current directory.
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
foreach ($toEnable as $ext) {
    if (!is_file($extDir . DIRECTORY_SEPARATOR . 'php_' . $ext . '.dll')) {
        $unavailable[] = $ext;
        continue;
    }
    $count = 0;
    $pattern = '/^[ \t]*;[ \t]*extension[ \t]*=[ \t]*"?(?:php_)?' . preg_quote($ext, '/') . '(?:\.dll)?"?[ \t]*$/mi';
    $text = preg_replace($pattern, 'extension=' . $ext, $text, 1, $count);
    if ($count === 0 && !preg_match('/^[ \t]*extension[ \t]*=[ \t]*"?(?:php_)?' . preg_quote($ext, '/') . '(?:\.dll)?"?[ \t]*$/mi', $text)) {
        $text = rtrim($text) . "\nextension=" . $ext . "\n";
    }
    $changes[] = 'extension=' . $ext;
}

$required = array_diff($unavailable, DEFAULT_DRIVERS);
if ($required !== []) {
    fail('these extensions have no DLL in ' . $extDir . ': ' . implode(', ', $required));
}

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
exit(0);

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

function fail(string $message): never
{
    fwrite(STDERR, "\n  ERROR: $message\n");
    exit(1);
}
