<?php

declare(strict_types=1);

namespace Examples\PoolsAndBreaker;

/** The dependency itself is failing (timeout, 5xx): evidence the circuit should count. */
final class GatewayDown extends \RuntimeException {}
