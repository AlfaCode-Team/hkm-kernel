<?php

declare(strict_types=1);

namespace Examples\Daemons\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Daemon\Downloader;

/**
 * A Downloader that "downloads" bytes the test chose, and records each URL.
 *
 * The installer takes its Downloader by constructor, so a test can hand it a
 * tampered archive without a network or a server.
 */
final class ScriptedDownloader implements Downloader
{
    /** @var list<string> */
    public array $fetched = [];

    public function __construct(private readonly string $body) {}

    public function fetch(string $url, string $destination): int
    {
        $this->fetched[] = $url;

        if (!is_dir(\dirname($destination))) {
            mkdir(\dirname($destination), 0775, true);
        }
        file_put_contents($destination, $this->body);

        return \strlen($this->body);
    }
}
