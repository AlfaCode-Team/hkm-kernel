<?php

declare(strict_types=1);

namespace Examples\Observability;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\MetricsPort;

/** GET /metrics — the request counts recorded so far, per route template and status. */
final class MetricsController
{
    public function __construct(private readonly MetricsPort $metrics) {}

    public function show(Request $request): Response
    {
        if (!$this->metrics instanceof FileMetrics) {
            return Response::json(['error' => 'bind FileMetrics to read metrics back'], 501);
        }

        return Response::json(['requests' => $this->metrics->requestCounts()]);
    }
}
