<?php

declare(strict_types=1);

namespace Examples\CliCommands;

use AlfacodeTeam\PhpIoCli\AbstractCommand;

/**
 * Declared ONLY in module.json commands[]: no constructor arguments, so the
 * kernel can register it by itself. Shows an argument and two options:
 *
 *   greet Ada
 *   greet Ada --shout --times=2
 */
final class GreetCommand extends AbstractCommand
{
    protected function configure(): void
    {
        $this->name        = 'greet';
        $this->description = 'Say hello';
        $this->addArgument('name', 'who to greet', required: true);
        $this->addOption('shout', 's', 'upper-case the greeting');
        $this->addOption('times', 't', 'how many times', acceptsValue: true, default: '1');
    }

    protected function handle(): int
    {
        $times = (int) $this->option('times');
        if ($times < 1) {
            $this->error('--times must be at least 1');

            return self::INVALID;
        }

        $line = 'Hello, ' . $this->argument('name') . '!';
        if ($this->hasOption('shout')) {
            $line = strtoupper($line);
        }

        for ($i = 0; $i < $times; $i++) {
            $this->info($line);
        }

        return self::SUCCESS;
    }
}
