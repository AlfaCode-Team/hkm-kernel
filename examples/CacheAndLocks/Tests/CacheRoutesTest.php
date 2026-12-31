<?php

declare(strict_types=1);

namespace Examples\CacheAndLocks\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;
use Examples\CacheAndLocks\Provider;
use Examples\Support\ExampleTestCase;
use Project\Infrastructure\FileCache;

/** The same port behind HTTP routes, with FileCache bound as app/bootstrap/app.php does. */
final class CacheRoutesTest extends ExampleTestCase
{
    public function test_the_routes(): void
    {
        $this->boot(modules: [Provider::class], ports: [CachePort::class => new FileCache($this->path('var/cache'))]);

        $this->get('/cache/hits')->assertOk()->assertExactJson(['hits' => 1]);
        $this->get('/cache/hits')->assertOk()->assertExactJson(['hits' => 2]);

        $this->get('/cache/report')->assertOk()->assertJsonFragment(['fromCache' => false]);
        $this->get('/cache/report')->assertOk()->assertJsonFragment(['fromCache' => true]);

        $this->get('/cache/lock')->assertOk()->assertExactJson(['acquired' => true, 'secondRefused' => true, 'releasedByToken' => true]);
        $this->get('/cache/lock')->assertOk()->assertJsonFragment(['acquired' => true]);

        $this->get('/cache/flush')->assertOk();
        $this->get('/cache/hits')->assertExactJson(['hits' => 1]);
    }
}
