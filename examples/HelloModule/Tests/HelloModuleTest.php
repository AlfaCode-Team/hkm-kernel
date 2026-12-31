<?php

declare(strict_types=1);

namespace Examples\HelloModule\Tests;

use Examples\HelloModule\Provider;
use Tests\Feature\Support\KernelTestCase;

final class HelloModuleTest extends KernelTestCase
{
    public function test_the_module_route_answers(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/hello')->assertOk()->assertExactJson(['message' => 'Hello, world!']);
    }

    public function test_a_route_parameter_reaches_the_action(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/hello/Ada')->assertOk()->assertExactJson(['message' => 'Hello, Ada!']);
    }

    /** {name:alpha}: the router refuses digits before any code of ours runs. */
    public function test_the_typed_parameter_is_enforced_by_the_router(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/hello/42')->assertNotFound();
    }

    public function test_every_response_carries_a_correlation_id(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/hello')->assertHeader('X-Correlation-ID');
    }
}
