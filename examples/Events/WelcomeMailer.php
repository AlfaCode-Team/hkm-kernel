<?php

declare(strict_types=1);

namespace Examples\Events;

/** A listener dependency, bound in Provider::register(). */
interface WelcomeMailer
{
    public function welcome(int $patientId, string $name): void;
}
