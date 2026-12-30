<?php

declare(strict_types=1);

namespace Examples\Observability;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{Span, TracerPort};

/**
 * TracerPort is injected like any port. The code never asks "is tracing on?":
 * a project that does not trace binds NullTracer::instance(), which does nothing.
 * (The kernel's own request span falls back to that no-op by itself, but does
 * not bind it for modules, so a module that injects TracerPort needs one bound.)
 */
final class OrderController
{
    public function __construct(private readonly TracerPort $tracer) {}

    public function show(Request $request, string $id): Response
    {
        // A child span for the slow part, inside the kernel's request span.
        $order = $this->tracer->measure('orders.lookup', static function (Span $span) use ($id): array {
            $span->setAttribute('order.id', $id);

            return ['id' => (int) $id, 'status' => 'paid'];
        });

        return Response::json([
            'order'         => $order,
            // What this service would send on to the NEXT one (an HTTP call, a
            // queued job) so the whole chain shares one trace.
            'traceparent'   => $this->tracer->traceparent(),
            'correlationId' => $request->attribute('correlation_id'),
        ]);
    }
}
