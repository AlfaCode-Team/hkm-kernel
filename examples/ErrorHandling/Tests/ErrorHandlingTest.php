<?php

declare(strict_types=1);

namespace Examples\ErrorHandling\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Error\ErrorPipeline;
use Examples\ErrorHandling\OnCallPager;
use Examples\ErrorHandling\Provider;
use Examples\Support\ExampleTestCase;

final class ErrorHandlingTest extends ExampleTestCase
{
    private OnCallPager $pager;

    protected function setUp(): void
    {
        parent::setUp();

        $this->pager = new OnCallPager();

        // Page on critical and warning; expected outcomes (info) page nobody.
        $this->use($this->builder()->withModules([Provider::class])->withErrorPipeline(
            ErrorPipeline::notifiers([$this->pager])->rules([
                'critical' => ['pager'],
                'warning'  => ['pager'],
                'info'     => [],
            ]),
        ));
    }

    public function test_a_validation_failure_is_a_422_with_the_fields(): void
    {
        $response = $this->postJson('/api/ward/admit', ['name' => '']);

        $response->assertUnprocessable()
            ->assertErrorCode('validation_failed')
            ->assertInvalid(['name']);
        self::assertSame(['name' => 'The patient name is required.'], $response->json()['error']['fields']);
        self::assertSame([], $this->pager->pages, 'an expected outcome pages nobody');
    }

    public function test_the_happy_path_is_untouched(): void
    {
        $this->postJson('/api/ward/admit', ['name' => 'Ada'])->assertCreated()->assertExactJson(['admitted' => 'Ada']);
    }

    public function test_a_service_exception_is_a_422_coded_by_its_layer(): void
    {
        $this->get('/api/ward/dispense')
            ->assertUnprocessable()
            ->assertErrorCode('pharmacy')
            ->assertSee('Paracetamol is out of stock on this ward.');

        self::assertSame('warning', $this->pager->pages[0]->severity);
    }

    public function test_an_exception_can_declare_its_own_status(): void
    {
        $this->get('/api/ward/beds/7/book')
            ->assertStatus(409)
            ->assertErrorCode('booking')
            ->assertSee('Bed 7 was just taken.');

        self::assertSame(['bed' => '7'], $this->pager->pages[0]->context);
    }

    public function test_a_security_exception_keeps_its_status_code(): void
    {
        $this->get('/api/ward/records')->assertForbidden()->assertErrorCode('ward.access');
    }

    /** Critical failures are masked: the client never sees the host name. */
    public function test_a_gateway_failure_is_a_masked_502(): void
    {
        $this->get('/api/ward/lab')
            ->assertStatus(502)
            ->assertErrorCode('lab')
            ->assertSee('An internal error occurred.')
            ->assertDontSee('lab-db-01');

        // ...but the notifier gets the real message, to act on it.
        self::assertSame('critical', $this->pager->pages[0]->severity);
        self::assertStringContainsString('lab-db-01', $this->pager->pages[0]->message);
    }

    public function test_an_unknown_exception_is_a_masked_500(): void
    {
        $this->get('/api/ward/crash')
            ->assertServerError()
            ->assertErrorCode('server_error')
            ->assertDontSee('hunter2');

        self::assertSame(\RuntimeException::class, $this->pager->pages[0]->exceptionClass);
    }

    public function test_app_debug_reveals_the_real_message_to_the_developer(): void
    {
        $this->setEnv('APP_DEBUG', 'true');

        $this->get('/api/ward/crash')->assertServerError()->assertSee('Connection refused');
    }

    /** One id ties together the response header, the envelope and the notifier's record. */
    public function test_the_request_id_links_the_client_to_the_log(): void
    {
        $response = $this->get('/api/ward/lab');

        $id = $response->header('X-Correlation-ID');
        self::assertNotEmpty($id);
        self::assertSame($id, $response->json()['error']['requestId']);
        self::assertSame($id, $this->pager->pages[0]->correlationId);
        self::assertSame('GET', $this->pager->pages[0]->requestMethod);
        self::assertSame('/api/ward/lab', $this->pager->pages[0]->requestPath);
    }

    /** A client-supplied correlation id is carried through, so a trace can span services. */
    public function test_an_incoming_correlation_id_is_propagated(): void
    {
        $this->get('/api/ward/lab', ['HTTP_X_CORRELATION_ID' => 'trace-abc-123'])
            ->assertHeader('X-Correlation-ID', 'trace-abc-123');

        self::assertSame('trace-abc-123', $this->pager->pages[0]->correlationId);
    }
}
