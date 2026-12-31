<?php

declare(strict_types=1);

namespace Examples\Observability\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{MetricsPort, NullMetrics, NullTracer, TracerPort};
use Examples\Observability\{ApiKeyLayer, MemoryMetrics, MemoryTracer, Provider};
use Examples\Support\ExampleTestCase;

/**
 * Bind a MetricsPort and a TracerPort and every request is measured — no code
 * in the module, no middleware to remember. The kernel does it OUTSIDE
 * security and routing, so 404s and denials are counted too.
 */
final class ObservabilityTest extends ExampleTestCase
{
    private MemoryMetrics $metrics;
    private MemoryTracer $tracer;

    protected function setUp(): void
    {
        parent::setUp();

        $this->metrics = new MemoryMetrics();
        $this->tracer  = new MemoryTracer();
    }

    private function bootObserved(array $security = []): void
    {
        $this->boot(
            modules:  [Provider::class],
            ports:    [MetricsPort::class => $this->metrics, TracerPort::class => $this->tracer],
            security: $security,
        );
    }

    public function test_every_request_emits_a_count_and_a_duration(): void
    {
        $this->bootObserved();

        $this->get('/orders/1')->assertOk();

        self::assertCount(1, $this->metrics->labels('http.server.requests'));
        self::assertCount(1, $this->metrics->labels('http.server.duration'));
        self::assertSame(
            ['method' => 'GET', 'route' => 'GET /orders/{id:num}', 'status' => '200'],
            $this->metrics->labels('http.server.requests')[0],
        );
    }

    /**
     * The route label is the TEMPLATE, never the path: three orders give one
     * time series, not three. That is what keeps a metrics bill bounded.
     */
    public function test_the_route_label_has_bounded_cardinality(): void
    {
        $this->bootObserved();

        foreach ([1, 22, 333] as $id) {
            $this->get('/orders/' . $id)->assertOk();
        }

        $routes = array_unique(array_column($this->metrics->labels('http.server.requests'), 'route'));
        self::assertSame(['GET /orders/{id:num}'], array_values($routes));
    }

    public function test_an_unmatched_request_is_counted_as_unmatched(): void
    {
        $this->bootObserved();

        $this->get('/no-such-page/123')->assertNotFound();

        self::assertSame(
            ['method' => 'GET', 'route' => 'unmatched', 'status' => '404'],
            $this->metrics->labels('http.server.requests')[0],
        );
    }

    /** A denied request still shows up — an attack is when the graph matters most. */
    public function test_a_denied_request_is_still_counted(): void
    {
        $this->bootObserved(security: [new ApiKeyLayer()]);

        $this->get('/orders/1')->assertUnauthorized();
        $this->get('/orders/1', ['HTTP_X_API_KEY' => 'let-me-in'])->assertOk();

        self::assertSame(['401', '200'], array_column($this->metrics->labels('http.server.requests'), 'status'));
    }

    /** The raw path goes on the SPAN (stored per trace), not on the metric. */
    public function test_each_request_gets_a_root_span_and_the_module_adds_a_child(): void
    {
        $this->bootObserved();

        $this->get('/orders/42')->assertOk();

        $root  = $this->tracer->span('http.request');
        $child = $this->tracer->span('orders.lookup');

        self::assertNotNull($root);
        self::assertTrue($root->ended);
        self::assertSame('/orders/42', $root->attributes['url.path']);
        self::assertSame(200, $root->attributes['http.response.status_code']);
        self::assertSame('GET /orders/{id:num}', $root->attributes['http.route']);

        self::assertSame('42', $child?->attributes['order.id']);
        self::assertSame($root->traceId, $child->traceId, 'one trace for the whole request');
    }

    /** A caller's W3C traceparent is continued: our spans join ITS trace. */
    public function test_an_inbound_traceparent_is_continued(): void
    {
        $this->bootObserved();
        $callerTrace = '4bf92f3577b34da6a3ce929d0e0e4736';

        $body = $this->get('/orders/7', ['HTTP_TRACEPARENT' => '00-' . $callerTrace . '-00f067aa0ba902b7-01'])
            ->assertOk()
            ->json();

        self::assertSame($callerTrace, $this->tracer->span('http.request')?->traceId);
        self::assertStringStartsWith('00-' . $callerTrace . '-', $body['traceparent'], 'and is forwarded downstream');
    }

    /** X-Correlation-ID: kept when the caller sends one, minted when not, always echoed. */
    public function test_the_correlation_id_is_propagated(): void
    {
        $this->bootObserved();

        $this->get('/orders/1', ['HTTP_X_CORRELATION_ID' => 'abc-123'])
            ->assertHeader('X-Correlation-ID', 'abc-123')
            ->assertJsonFragment(['correlationId' => 'abc-123']);
        self::assertSame('abc-123', $this->tracer->span('http.request')?->attributes['correlation.id']);

        $minted = $this->get('/orders/1')->header('X-Correlation-ID');
        self::assertNotEmpty($minted, 'one is generated when the caller sent none');

        // Even a 404 carries it, so a user's bug report can be found in the logs.
        $this->get('/nowhere', ['HTTP_X_CORRELATION_ID' => 'lost-1'])->assertHeader('X-Correlation-ID', 'lost-1');
    }

    /**
     * With nothing bound the kernel binds shared no-ops: the request behaves the
     * same, and a controller that injects TracerPort gets NullTracer.
     */
    public function test_with_nothing_bound_requests_behave_the_same(): void
    {
        $kernel = $this->boot(modules: [Provider::class]);

        $this->get('/orders/5')->assertOk()->assertJsonFragment(['traceparent' => '']);
        self::assertSame(NullTracer::instance(), $kernel->container()->make(TracerPort::class));
        self::assertSame(NullMetrics::instance(), $kernel->container()->make(MetricsPort::class));
    }
}