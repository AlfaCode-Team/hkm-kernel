<?php

declare(strict_types=1);

namespace Examples\Waf;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\LoggerPort;

/**
 * A minimal LoggerPort that appends one JSON line per record to a file, so the
 * runnable example has somewhere to show what the WAF blocked (var/waf.log).
 * The kernel ships no logger adapter; a real project binds its own (Monolog, …).
 */
final class FileLogger implements LoggerPort
{
    public function __construct(private readonly string $file) {}

    public function emergency(string|\Stringable $message, array $context = []): void { $this->log('emergency', $message, $context); }
    public function alert(string|\Stringable $message, array $context = []): void     { $this->log('alert', $message, $context); }
    public function critical(string|\Stringable $message, array $context = []): void  { $this->log('critical', $message, $context); }
    public function error(string|\Stringable $message, array $context = []): void     { $this->log('error', $message, $context); }
    public function warning(string|\Stringable $message, array $context = []): void   { $this->log('warning', $message, $context); }
    public function notice(string|\Stringable $message, array $context = []): void    { $this->log('notice', $message, $context); }
    public function info(string|\Stringable $message, array $context = []): void      { $this->log('info', $message, $context); }
    public function debug(string|\Stringable $message, array $context = []): void     { $this->log('debug', $message, $context); }

    public function log(string $level, string|\Stringable $message, array $context = []): void
    {
        $line = json_encode(
            ['time' => gmdate('c'), 'level' => $level, 'message' => (string) $message, 'context' => $context],
            JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE,
        );

        // LOCK_EX: php -S is single-process, but a real server may run several workers.
        @file_put_contents($this->file, $line . "\n", FILE_APPEND | LOCK_EX);
    }
}
