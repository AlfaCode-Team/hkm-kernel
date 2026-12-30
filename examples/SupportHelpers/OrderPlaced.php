<?php

declare(strict_types=1);

namespace Examples\SupportHelpers;

final class OrderPlaced
{
    public function __construct(public readonly int $orderId, public readonly int $total) {}
}
