<?php

declare(strict_types=1);

namespace Examples\PoolsAndBreaker;

/** A stand-in for a remote payment API, told how to behave by the caller. */
final class PaymentGateway
{
    public int $calls = 0;

    /** @param ''|'down'|'declined' $mode */
    public function charge(int $cents, string $mode = ''): string
    {
        $this->calls++;

        return match ($mode) {
            'down'     => throw new GatewayDown('gateway timed out'),
            'declined' => throw new CardDeclined('card declined'),
            default    => 'charged ' . $cents,
        };
    }
}
