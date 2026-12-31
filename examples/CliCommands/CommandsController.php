<?php

declare(strict_types=1);

namespace Examples\CliCommands;

use AlfacodeTeam\PhpIoCli\AbstractCommand;
use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Cli\CliPipeline;

/** GET /commands — the same command list `php app/console.php list` prints. */
final class CommandsController
{
    public function __construct(private readonly CliPipeline $cli) {}

    public function index(Request $request): Response
    {
        $commands = [];
        foreach ($this->cli->application()->all() as $command) {
            /** @var AbstractCommand $command */
            $commands[$command->getName()] = $command->getDescription();
        }
        ksort($commands);

        return Response::json(['commands' => $commands]);
    }
}
