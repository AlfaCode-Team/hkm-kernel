<?php

declare(strict_types=1);

namespace Examples\Support;

use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * Every example is a project you can serve. This proves it, the way a user
 * would: start PHP's built-in server on the example's app/public/index.php,
 * send the requests its example.json lists over real HTTP, check each answer.
 *
 * It runs on Linux, macOS and Windows in CI, so "works on my machine" is not
 * enough for an example to pass. Each example starts from an empty var/ (its
 * SQLite file, cache and queue), exactly like a fresh checkout.
 */
final class ServeExamplesTest extends TestCase
{
    /** @return iterable<string, array{string}> */
    public static function examples(): iterable
    {
        foreach (glob(\dirname(__DIR__) . '/*/example.json') ?: [] as $file) {
            $dir = \dirname($file);
            yield basename($dir) => [$dir];
        }
    }

    #[DataProvider('examples')]
    public function test_the_example_serves_what_it_documents(string $dir): void
    {
        $spec = json_decode((string) file_get_contents($dir . '/example.json'), true, flags: JSON_THROW_ON_ERROR);
        self::assertNotEmpty($spec['smoke'] ?? [], basename($dir) . '/example.json lists no smoke requests');
        self::assertFileExists($dir . '/proj.json', 'without proj.json, `hkm run` does not see a project');

        self::removeTree($dir . '/var');

        $port   = self::freePort();
        $server = self::start($dir, $port);

        try {
            foreach ($spec['smoke'] as $i => $step) {
                $method = strtoupper($step['method'] ?? 'GET');
                [$status, $body] = self::request($port, $method, $step['path'], $step['headers'] ?? [], $step['body'] ?? null);
                $label = sprintf('%s step %d: %s %s', basename($dir), $i + 1, $method, $step['path']);

                self::assertSame((int) $step['status'], $status, $label . "\n" . $body . self::serverLog($server));

                if (isset($step['contains'])) {
                    self::assertStringContainsString($step['contains'], $body, $label);
                }
            }
        } finally {
            self::stop($server);
        }
    }

    // ── The server ──────────────────────────────────────────────────────────

    /** @return array{process: resource, log: string} */
    private static function start(string $dir, int $port): array
    {
        $public = $dir . '/app/public';
        $log    = tempnam(sys_get_temp_dir(), 'hkm-serve-');

        // An argument LIST, not a command string: no shell, so the same call
        // works under cmd.exe and sh, and proc_terminate() stops PHP itself
        // rather than a shell wrapped around it.
        $process = proc_open(
            [PHP_BINARY, '-S', '127.0.0.1:' . $port, '-t', $public, $public . '/index.php'],
            [0 => ['pipe', 'r'], 1 => ['file', $log, 'a'], 2 => ['file', $log, 'a']],
            $pipes,
            $dir,
        );
        self::assertIsResource($process, 'could not start php -S');
        fclose($pipes[0]);

        // Wait until it accepts connections (a cold start on a CI runner can
        // take a few seconds), but no longer than 20s.
        $deadline = microtime(true) + 20;
        while (microtime(true) < $deadline) {
            $socket = @stream_socket_client('tcp://127.0.0.1:' . $port, $errno, $error, 0.5);
            if ($socket !== false) {
                fclose($socket);

                return ['process' => $process, 'log' => $log];
            }
            if (!proc_get_status($process)['running']) {
                break;
            }
            usleep(100_000);
        }

        $server = ['process' => $process, 'log' => $log];
        $tail   = self::serverLog($server);
        self::stop($server);
        self::fail('php -S did not start for ' . basename($dir) . $tail);
    }

    /** @param array{process: resource, log: string} $server */
    private static function stop(array $server): void
    {
        proc_terminate($server['process']);
        proc_close($server['process']);
        @unlink($server['log']);
    }

    /** @param array{process: resource, log: string} $server */
    private static function serverLog(array $server): string
    {
        $log = is_file($server['log']) ? trim((string) file_get_contents($server['log'])) : '';

        return $log === '' ? '' : "\n--- php -S log ---\n" . substr($log, -2000);
    }

    /**
     * @param array<string, string> $headers
     * @return array{int, string}
     */
    private static function request(int $port, string $method, string $path, array $headers, ?string $body): array
    {
        $lines = [];
        foreach ($headers as $name => $value) {
            $lines[] = $name . ': ' . $value;
        }

        $context = stream_context_create(['http' => [
            'method'          => $method,
            'header'          => implode("\r\n", $lines),
            'content'         => $body ?? '',
            'ignore_errors'   => true,  // a 404 is an answer to check, not a failure
            'follow_location' => 0,
            'timeout'         => 20,
        ]]);

        $response = @file_get_contents('http://127.0.0.1:' . $port . $path, false, $context);
        /** @var list<string> $http_response_header */
        $statusLine = $http_response_header[0] ?? '';

        self::assertMatchesRegularExpression('#^HTTP/\S+ \d{3}#', $statusLine, "no HTTP response for {$method} {$path}");

        return [(int) explode(' ', $statusLine)[1], (string) $response];
    }

    private static function freePort(): int
    {
        $socket = stream_socket_server('tcp://127.0.0.1:0', $errno, $error);
        self::assertNotFalse($socket, 'no free port: ' . $error);
        $name = (string) stream_socket_get_name($socket, false);
        fclose($socket);

        return (int) substr($name, strrpos($name, ':') + 1);
    }

    private static function removeTree(string $dir): void
    {
        if (!is_dir($dir)) {
            return;
        }

        $items = new \RecursiveIteratorIterator(
            new \RecursiveDirectoryIterator($dir, \FilesystemIterator::SKIP_DOTS),
            \RecursiveIteratorIterator::CHILD_FIRST,
        );
        foreach ($items as $item) {
            $item->isDir() ? @rmdir($item->getPathname()) : @unlink($item->getPathname());
        }
        @rmdir($dir);
    }
}
