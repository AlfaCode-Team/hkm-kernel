<?php

declare(strict_types=1);

namespace Examples\Scheduling;

use AlfacodeTeam\PhpIoCli\AbstractCommand;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;

/**
 * The target of the `command` task. A scheduled command runs through the same
 * CLI pipeline as typing `hkm sessions:prune --older-than=30`.
 *
 * It prints nothing on purpose: a scheduled run has no terminal to print to.
 * It leaves its trace in the cache, where the test and GET /schedule read it.
 */
final class PruneSessionsCommand extends AbstractCommand
{
    public function __construct(private readonly CachePort $cache)
    {
        parent::__construct();
    }

    protected function configure(): void
    {
        $this->name        = 'sessions:prune';
        $this->description = 'Forget sessions older than N days';
        $this->addOption('older-than', '', 'age in days', acceptsValue: true, default: '7');
    }

    protected function handle(): int
    {
        $runs = (int) ($this->cache->get('example.prune.runs') ?? 0);
        $this->cache->set('example.prune.runs', $runs + 1);
        $this->cache->set('example.prune.days', (string) $this->option('older-than'));

        return self::SUCCESS;
    }
}
