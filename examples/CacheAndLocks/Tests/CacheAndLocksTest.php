<?php

declare(strict_types=1);

namespace Examples\CacheAndLocks\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\LockTimeoutException;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\CachePort;
use Examples\CacheAndLocks\ReportCache;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;
use Project\Infrastructure\FileCache;
use Project\Infrastructure\InMemoryCache;

/**
 * The SAME assertions against two CachePort adapters.
 *
 * That is the benefit of a port: every test below runs twice, once on files
 * and once in memory, and not one line of it knows which. A Redis adapter
 * would be a third row in adapters(), nothing more.
 *
 * No kernel boot is needed — the port is a plain interface.
 */
final class CacheAndLocksTest extends TestCase
{
    private string $dir;

    protected function setUp(): void
    {
        $this->dir = str_replace('\\', '/', sys_get_temp_dir()) . '/hkm-example-cache-' . bin2hex(random_bytes(6));
    }

    protected function tearDown(): void
    {
        self::rmrf($this->dir);
    }

    /** @return array<string, array{\Closure(string): CachePort}> */
    public static function adapters(): array
    {
        return [
            // Shared across processes on one host (web + CLI + worker).
            'file'   => [static fn(string $dir): CachePort => new FileCache($dir . '/var/cache')],
            // This process only: tests, single-process CLI tools.
            'memory' => [static fn(string $dir): CachePort => new InMemoryCache()],
        ];
    }

    // ── Values ───────────────────────────────────────────────────────────────

    #[DataProvider('adapters')]
    public function test_set_get_has_delete(\Closure $make): void
    {
        $cache = $make($this->dir);

        self::assertNull($cache->get('user:1'), 'a miss is null');
        self::assertFalse($cache->has('user:1'));

        self::assertTrue($cache->set('user:1', ['name' => 'Ada']));
        self::assertTrue($cache->has('user:1'));
        self::assertSame(['name' => 'Ada'], $cache->get('user:1'), 'arrays round-trip intact');

        self::assertTrue($cache->delete('user:1'));
        self::assertFalse($cache->has('user:1'));
    }

    /**
     * TTL without sleeping: a NEGATIVE ttl stores an entry that is already
     * past its expiry, which is exactly what a real entry looks like once its
     * TTL has run out. Both adapters then report a miss.
     */
    #[DataProvider('adapters')]
    public function test_an_expired_entry_reads_as_a_miss(\Closure $make): void
    {
        $cache = $make($this->dir);

        $cache->set('fresh', 'yes', 60);
        $cache->set('stale', 'yes', -1);

        self::assertSame('yes', $cache->get('fresh'));
        self::assertFalse($cache->has('stale'));
        self::assertNull($cache->get('stale'));
    }

    #[DataProvider('adapters')]
    public function test_remember_runs_the_expensive_build_once(\Closure $make): void
    {
        $reports = new ReportCache($make($this->dir));

        $first  = $reports->daily('2026-12-30');
        $second = $reports->daily('2026-12-30');

        self::assertSame($first, $second);
        self::assertSame(1, $reports->builds, 'the second call was served from the cache');
    }

    #[DataProvider('adapters')]
    public function test_increment_counts_from_zero(\Closure $make): void
    {
        $cache = $make($this->dir);

        self::assertSame(1, $cache->increment('hits'));
        self::assertSame(6, $cache->increment('hits', 5));
        self::assertSame(6, (int) $cache->get('hits'));
    }

    #[DataProvider('adapters')]
    public function test_delete_pattern_and_flush(\Closure $make): void
    {
        $cache = $make($this->dir);
        $cache->set('user:1', 'a');
        $cache->set('user:2', 'b');
        $cache->set('order:1', 'c');

        // '*' is the only wildcard; it matches the ORIGINAL key, on both adapters.
        self::assertSame(2, $cache->deletePattern('user:*'));
        self::assertFalse($cache->has('user:1'));
        self::assertTrue($cache->has('order:1'));

        self::assertTrue($cache->flush());
        self::assertFalse($cache->has('order:1'));
    }

    // ── Locks ────────────────────────────────────────────────────────────────

    #[DataProvider('adapters')]
    public function test_a_held_lock_refuses_a_second_owner(\Closure $make): void
    {
        $cache = $make($this->dir);

        $mine   = $cache->lock('invoice:7', 30);
        $theirs = $cache->lock('invoice:7', 30);

        self::assertTrue($mine->acquire());
        self::assertFalse($theirs->acquire(), 'one holder at a time');
        self::assertFalse($theirs->release(), 'a non-owner cannot release it');

        self::assertTrue($mine->release());
        self::assertTrue($theirs->acquire(), 'free again once released');
        $theirs->release();
    }

    /**
     * The owner token is how a lock taken in one place (a request) is released
     * in another (the job that finished the work): restoreLock() reattaches by
     * token without acquiring.
     */
    #[DataProvider('adapters')]
    public function test_restore_lock_by_owner_token(\Closure $make): void
    {
        $cache = $make($this->dir);

        $lock = $cache->lock('export:9', 30);
        self::assertTrue($lock->acquire());
        $token = $lock->owner();

        self::assertFalse($cache->restoreLock('export:9', 'not-the-token')->release());
        self::assertTrue($cache->restoreLock('export:9', $token)->release());

        self::assertTrue($cache->lock('export:9', 30)->acquire(), 'the restored release freed it');
    }

    #[DataProvider('adapters')]
    public function test_service_code_skips_work_another_owner_is_doing(\Closure $make): void
    {
        $cache   = $make($this->dir);
        $reports = new ReportCache($cache);

        $other = $cache->lock('report:rebuild', 60);
        self::assertTrue($other->acquire());

        $ran = false;
        self::assertFalse($reports->rebuildExclusively(function () use (&$ran): void { $ran = true; }));
        self::assertFalse($ran);

        $other->release();
        self::assertTrue($reports->rebuildExclusively(function () use (&$ran): void { $ran = true; }));
        self::assertTrue($ran);
    }

    /** block() waits up to N seconds, then gives up loudly rather than hanging. */
    #[DataProvider('adapters')]
    public function test_block_times_out_with_a_lock_timeout_exception(\Closure $make): void
    {
        $cache = $make($this->dir);
        $holder = $cache->lock('migrate', 30);
        self::assertTrue($holder->acquire());

        try {
            $cache->lock('migrate', 30)->block(1);
            self::fail('block() should have timed out');
        } catch (LockTimeoutException $e) {
            self::assertStringContainsString('migrate', $e->getMessage());
        } finally {
            $holder->release();
        }
    }

    /** block() with a callback releases the lock even when the callback throws. */
    #[DataProvider('adapters')]
    public function test_block_with_a_callback_always_releases(\Closure $make): void
    {
        $cache = $make($this->dir);

        self::assertSame('done', $cache->lock('seed', 30)->block(1, static fn(): string => 'done'));

        try {
            $cache->lock('seed', 30)->block(1, static function (): never {
                throw new \RuntimeException('boom');
            });
        } catch (\RuntimeException) {
        }

        self::assertTrue($cache->lock('seed', 30)->acquire(), 'not stranded by the throw');
    }

    private static function rmrf(string $dir): void
    {
        if (!is_dir($dir)) {
            return;
        }

        $items = new \RecursiveIteratorIterator(
            new \RecursiveDirectoryIterator($dir, \FilesystemIterator::SKIP_DOTS),
            \RecursiveIteratorIterator::CHILD_FIRST,
        );
        foreach ($items as $item) {
            $item->isDir() ? @rmdir($item->getPathname()) : @unlink($item->getPathname());
        }
        @rmdir($dir);
    }
}
