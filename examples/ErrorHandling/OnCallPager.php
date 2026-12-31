<?php

declare(strict_types=1);

namespace Examples\ErrorHandling;

use AlfacodeTeam\PhpServicePlatform\Kernel\Error\Contracts\NotifierContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Error\ErrorContext;

/**
 * A custom notifier: stands in for Slack, PagerDuty or e-mail. It receives an
 * ErrorContext (class, message, severity, layer, correlation id, request, a
 * compact trace), never the live request or the raw exception.
 *
 * It keeps what it saw in memory (the tests read it) and, when given a file,
 * appends one JSON line per page (the served app writes var/logs/pages.log).
 * A notifier must never throw; ErrorPipeline swallows it if one does anyway.
 */
final class OnCallPager implements NotifierContract
{
    /** @var list<ErrorContext> */
    public array $pages = [];

    public function __construct(private readonly ?string $file = null) {}

    public function name(): string
    {
        return 'pager';
    }

    public function notify(ErrorContext $context): void
    {
        $this->pages[] = $context;

        if ($this->file !== null) {
            $line = json_encode([
                'severity'      => $context->severity,
                'exception'     => $context->exceptionClass,
                'layer'         => $context->layer,
                'message'       => $context->message,
                'correlationId' => $context->correlationId,
                'request'       => $context->requestMethod . ' ' . $context->requestPath,
            ]);
            @file_put_contents($this->file, $line . "\n", FILE_APPEND | LOCK_EX);
        }
    }
}
