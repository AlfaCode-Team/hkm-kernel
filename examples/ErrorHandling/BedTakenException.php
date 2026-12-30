<?php

declare(strict_types=1);

namespace Examples\ErrorHandling;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\HttpStatusAware;
use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\ServiceException;

/**
 * Your own exception, choosing its own HTTP status. HttpStatusAware wins over
 * the built-in mapping (ServiceException alone would be a 422).
 *
 * WHY extend ServiceException: it is "warning" severity, so its message is
 * written for the client and shown. A plain \RuntimeException implementing
 * HttpStatusAware would get the status too, but stay critical and masked.
 */
final class BedTakenException extends ServiceException implements HttpStatusAware
{
    public static function bed(string $id): self
    {
        return new self("Bed {$id} was just taken. Pick another bed.", layer: 'booking', context: ['bed' => $id]);
    }

    public function httpStatus(): int
    {
        return 409;
    }
}
