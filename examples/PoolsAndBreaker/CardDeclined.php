<?php

declare(strict_types=1);

namespace Examples\PoolsAndBreaker;

/** The dependency WORKED and said no. Not a reason to stop calling it. */
final class CardDeclined extends \RuntimeException {}
