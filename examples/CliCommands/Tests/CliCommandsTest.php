<?php

declare(strict_types=1);

namespace Examples\CliCommands\Tests;

use AlfacodeTeam\PhpIoCli\BufferIO;
use Examples\CliCommands\Provider;
use Examples\Support\ExampleTestCase;

/**
 * Commands run exactly as the console runs them — `$kernel->cli()->run(argv)` —
 * and return the exit code. Output is captured on both channels: BufferIO for
 * what goes through the command's IO, and an output buffer for the display
 * components (alerts, tables) that php-io-cli echoes directly.
 */
final class CliCommandsTest extends ExampleTestCase
{
    protected function setUp(): void
    {
        parent::setUp();
        $this->boot(modules: [Provider::class]);
    }

    public function test_a_module_json_command_runs_with_its_argument(): void
    {
        [$code, $output] = $this->console('greet', 'Ada');

        self::assertSame(0, $code);
        self::assertStringContainsString('Hello, Ada!', $output);
    }

    public function test_options_change_what_the_command_does(): void
    {
        [$code, $output] = $this->console('greet', 'Ada', '--shout', '--times=2');

        self::assertSame(0, $code);
        self::assertSame(2, substr_count($output, 'HELLO, ADA!'));
    }

    public function test_bad_input_returns_the_invalid_exit_code(): void
    {
        self::assertSame(2, $this->console('greet')[0], 'missing required argument');
        self::assertSame(2, $this->console('greet', 'Ada', '--times=0')[0], 'rejected by the command');
        self::assertSame(2, $this->console('greet', 'Ada', '--shoot')[0], 'a misspelt option is not ignored');
    }

    /** Commands registered in boot() keep state through their injected service. */
    public function test_boot_registered_commands_share_an_injected_service(): void
    {
        self::assertSame(0, $this->console('stock:add', 'pen', '5')[0]);
        [$code, $output] = $this->console('stock:add', 'pen', '3');

        self::assertSame(0, $code);
        self::assertStringContainsString('pen: 8 in stock', $output);

        [$code, $output] = $this->console('stock:show', 'pen');
        self::assertSame(0, $code);
        self::assertStringContainsString('pen: 8', $output);
        self::assertSame(8, $this->cache->get('example.stock.pen'), 'the CachePort the kernel was given');
    }

    public function test_a_failing_command_returns_exit_code_1(): void
    {
        [$code, $output] = $this->console('stock:show', 'nothing');

        self::assertSame(1, $code);
        self::assertStringContainsString('unknown item [nothing]', $output);
    }

    public function test_an_unknown_command_is_invalid(): void
    {
        [$code, $output] = $this->console('gret', 'Ada');

        self::assertSame(2, $code);
        self::assertStringContainsString('Command not found', $output);
    }

    public function test_every_way_of_registering_ends_up_on_the_cli(): void
    {
        $app = $this->kernel->cli()->application();

        foreach (['greet', 'stock:add', 'stock:show', 'schedule:run'] as $name) {
            self::assertTrue($app->has($name), $name);
        }
    }

    public function test_the_http_route_lists_the_commands(): void
    {
        $commands = $this->get('/commands')->assertOk()->json()['commands'];

        self::assertSame('Say hello', $commands['greet']);
        self::assertSame('Add units of an item to stock', $commands['stock:add']);
    }

    /** @return array{int, string} exit code, everything the command printed */
    private function console(string ...$arguments): array
    {
        $io  = new BufferIO();
        $cli = $this->kernel->cli();
        $cli->application()->withIO($io);

        ob_start();
        try {
            $code = $cli->run(['hkm', ...$arguments]);
        } finally {
            $echoed = (string) ob_get_clean();
        }

        return [$code, $echoed . $io->getOutput()];
    }
}
