<?php

declare(strict_types=1);

namespace Examples\SupportHelpers;

final class OrderPaid
{
    public function __construct(public readonly int $orderId) {}
}
