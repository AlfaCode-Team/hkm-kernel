<?php

declare(strict_types=1);

namespace Examples\RouteLabels\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\BootFailureException;
use Examples\RouteLabels\InvoiceController;
use Examples\RouteLabels\Provider;
use Examples\Support\ExampleTestCase;

final class RouteLabelsTest extends ExampleTestCase
{
    /** @return array{audit: list<array<string, mixed>>, usage: array<string, int>, events: list<array<string, mixed>>} */
    private function ledger(): array
    {
        return $this->get('/invoices/ledger')->assertOk()->json();
    }

    public function test_a_successful_request_is_audited_counted_and_announced(): void
    {
        $this->boot(modules: [Provider::class]);

        $response = $this->postJson('/invoices', ['amount' => 2500])->assertCreated();
        $id       = $response->header('X-Correlation-ID');
        $ledger   = $this->ledger();

        self::assertSame(['invoices.created' => 1, 'invoices.total' => 1], $ledger['usage']);

        self::assertCount(1, $ledger['audit']);
        self::assertSame('invoice.create', $ledger['audit'][0]['action']);
        self::assertSame('POST /invoices', $ledger['audit'][0]['route']);
        self::assertSame(201, $ledger['audit'][0]['status']);
        self::assertSame($id, $ledger['audit'][0]['correlation_id']);

        self::assertSame(
            [['name' => 'invoice.created', 'route' => 'POST /invoices', 'status' => 201, 'correlationId' => $id]],
            $ledger['events'],
        );
    }

    public function test_route_parameters_reach_the_audit_record(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->get('/invoices/42')->assertOk();
        $audit = $this->ledger()['audit'][0];

        self::assertSame('invoice.view', $audit['action']);
        self::assertSame('GET /invoices/{id:num}', $audit['route']);   // the template, not the raw path
        self::assertSame('42', $audit['param.id']);
    }

    /** A 4xx means it did not happen: no audit, no count, no event. */
    public function test_a_refused_request_records_nothing(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->postJson('/invoices', ['amount' => 0])->assertUnprocessable();

        self::assertSame(['audit' => [], 'usage' => [], 'events' => []], $this->ledger());
    }

    /** HEAD is served by the GET route as a courtesy; it is not a "view". */
    public function test_a_head_request_records_nothing(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->call('HEAD', '/invoices/42')->assertOk()->assertEmptyBody();

        self::assertSame(['audit' => [], 'usage' => [], 'events' => []], $this->ledger());
    }

    /** Observing the work must never undo it: a throwing sink is caught. */
    public function test_a_throwing_sink_never_breaks_the_response(): void
    {
        $this->boot(modules: [Provider::class]);

        $this->post('/invoices/7/void')->assertOk()->assertExactJson(['id' => 7, 'voided' => true]);

        $ledger = $this->ledger();
        self::assertSame([], $ledger['audit'], 'the audit sink threw');
        self::assertSame(['invoices.voided' => 1], $ledger['usage'], 'the other labels still applied');
    }

    /** A label is a promise to record something; a malformed one fails the boot. */
    public function test_a_malformed_label_fails_the_boot(): void
    {
        $this->expectException(BootFailureException::class);
        $this->expectExceptionMessageMatches('/metric label \[Invoices Created\]/');

        $this->boot(modules: [Provider::class], routes: [[
            'method' => 'GET', 'path' => '/bad', 'handler' => InvoiceController::class . '@show',
            'metric' => 'Invoices Created',
        ]]);
    }
}
