<?php

declare(strict_types=1);

namespace Examples\OpenApiSpec\Tests;

use AlfacodeTeam\PhpIoCli\BufferIO;
use AlfacodeTeam\PhpServicePlatform\Commands\Spec\SpecGenerateCommand;
use AlfacodeTeam\PhpServicePlatform\Kernel\Spec\RouteSpecGenerator;
use Examples\OpenApiSpec\Provider;
use Examples\Support\ExampleTestCase;

/**
 * An OpenAPI document generated from the compiled route manifest: no
 * annotations, nothing executed, and the parameter patterns are the router's
 * own regexes — the spec says exactly what the router accepts.
 */
final class OpenApiSpecTest extends ExampleTestCase
{
    /** @return array<string, mixed> */
    private function spec(RouteSpecGenerator $generator): array
    {
        $this->boot(modules: [Provider::class]);

        return json_decode($generator->generate($this->manifest('route-manifest.php'))->toJson(), true, 512, JSON_THROW_ON_ERROR);
    }

    public function test_every_route_becomes_a_path(): void
    {
        $spec = $this->spec(new RouteSpecGenerator(title: 'Library API', version: '2.0.0'));

        self::assertSame('3.1.0', $spec['openapi']);
        self::assertSame(['title' => 'Library API', 'version' => '2.0.0'], array_intersect_key($spec['info'], ['title' => 1, 'version' => 1]));
        self::assertArrayHasKey('get', $spec['paths']['/books']);
        self::assertArrayHasKey('post', $spec['paths']['/books']);
        self::assertSame('books.show', $spec['paths']['/books/{id}']['get']['operationId'], 'the route name is the operationId');
    }

    /**
     * A {slug:slug} is documented with the very regex the router enforces;
     * {id:num} becomes an integer, the one type a generated client should not
     * treat as a string.
     */
    public function test_typed_parameters_carry_the_routers_pattern(): void
    {
        $spec = $this->spec(new RouteSpecGenerator());

        $id = $spec['paths']['/books/{id}']['get']['parameters'][0];
        self::assertSame('id', $id['name']);
        self::assertSame('path', $id['in']);
        self::assertTrue($id['required']);
        self::assertSame('integer', $id['schema']['type']);

        $slug = $spec['paths']['/authors/{slug}']['get']['parameters'][0];
        self::assertSame('^[a-zA-Z0-9_-]+$', $slug['schema']['pattern']);
        $this->get('/authors/jane-austen')->assertOk();
        $this->get('/authors/jane%20austen')->assertNotFound();

        // And it is true: the router refuses what the pattern refuses.
        $this->get('/books/1')->assertOk();
        $this->get('/books/abc')->assertNotFound();
    }

    public function test_internal_routes_can_be_left_out_and_a_server_added(): void
    {
        $spec = $this->spec(new RouteSpecGenerator(
            excludePrefixes: ['/internal'],
            serverUrl:       'https://api.example.test/',
        ));

        self::assertArrayNotHasKey('/internal/health', $spec['paths']);
        self::assertSame([['url' => 'https://api.example.test']], $spec['servers'], 'trailing slash trimmed');
    }

    /** The module serves its own live spec. */
    public function test_the_spec_is_served_over_http(): void
    {
        $this->boot(modules: [Provider::class]);

        $spec = $this->get('/openapi.json', ['HTTP_HOST' => 'localhost:8000'])->assertOk()->json();

        self::assertArrayHasKey('/books/{id}', $spec['paths']);
        self::assertArrayNotHasKey('/internal/health', $spec['paths']);
        self::assertArrayNotHasKey('/openapi.json', $spec['paths']);
        self::assertSame('http://localhost:8000', $spec['servers'][0]['url']);
    }

    /** `hkm cli spec:generate` writes the same document to a file, e.g. in CI. */
    public function test_the_spec_generate_command_writes_a_file(): void
    {
        $this->boot(modules: [Provider::class]);  // compiles var/cache/manifests/route-manifest.php

        $io = new BufferIO();
        // The command's alert/table output goes straight to STDOUT, not through
        // the IO, so it is buffered here to keep the test silent.
        ob_start();
        try {
            $status = (new SpecGenerateCommand())->execute([
                '--output', 'build/openapi.json',
                '--title', 'Library API',
                '--exclude', '/internal',
            ], $io);
        } finally {
            ob_end_clean();
        }

        self::assertSame(0, $status);
        self::assertFileExists($this->path('build/openapi.json'));

        $spec = json_decode((string) file_get_contents($this->path('build/openapi.json')), true, 512, JSON_THROW_ON_ERROR);
        self::assertSame('Library API', $spec['info']['title']);
        self::assertArrayHasKey('/books', $spec['paths']);
        self::assertArrayNotHasKey('/internal/health', $spec['paths']);
    }
}
