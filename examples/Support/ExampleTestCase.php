<?php

declare(strict_types=1);

namespace Examples\Support;

use AlfacodeTeam\PhpServicePlatform\Kernel\Kernel;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{CachePort, DatabasePort, QueuePort};
use AlfacodeTeam\PhpServicePlatform\Kernel\Support\Paths;
use Tests\Feature\Support\KernelTestCase;

/**
 * The bench every example's test runs on.
 *
 * KernelTestCase::boot() covers the common case. Some examples show a builder
 * option it does not take (an error pipeline, an allow-list route policy, a
 * worker secret), so builder() hands back the same configured builder for the
 * test to finish and build: same temp root, same fakes, same isolation.
 */
abstract class ExampleTestCase extends KernelTestCase
{
    /**
     * A builder with this test's paths and fake ports; finish it, then use().
     *
     * @param list<object>|null $security the gateway layers; null = a pass-through one
     */
    protected function builder(?array $security = null): Kernel
    {
        Paths::setBase($this->root);
        Paths::setProject($this->root);

        return Kernel::configure()
            ->withBasePath($this->root)
            ->withProjectPath($this->root)
            ->withPorts([
                DatabasePort::class => $this->db,
                CachePort::class    => $this->cache,
                QueuePort::class    => $this->queue,
            ])
            ->withSecurity($security ?? [$this->security]);
    }

    /** Build $builder and make it the kernel get()/post() dispatch to. */
    protected function use(Kernel $builder): Kernel
    {
        return $this->kernel = $builder->build();
    }

    /** This test's scratch root, with forward slashes, for building paths on any OS. */
    protected function path(string $relative = ''): string
    {
        $root = str_replace('\\', '/', $this->root);

        return $relative === '' ? $root : $root . '/' . ltrim($relative, '/');
    }
}
