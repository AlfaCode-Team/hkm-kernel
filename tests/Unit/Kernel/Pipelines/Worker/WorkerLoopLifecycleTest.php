<?php

declare(strict_types=1);

namespace Tests\Unit\Kernel\Pipelines\Worker;

use AlfacodeTeam\PhpServicePlatform\Kernel\Container\CoreContainer;
use AlfacodeTeam\PhpServicePlatform\Kernel\Error\ErrorPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\Contracts\JobContract;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\JobPayload;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\JobResult;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerLoop;
use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\WorkerPipeline;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\QueuePort;
use AlfacodeTeam\PhpServicePlatform\Kernel\Support\Paths;
use PHPUnit\Framework\Attributes\CoversClass;
use PHPUnit\Framework\TestCase;

/**
 * What the worker tells the queue after a job runs, and how it finds the job.
 *
 * Four gaps the examples ran into:
 *   - a job out of attempts was ACKED — deleted — never dead-lettered;
 *   - `attempts` counts earlier runs (a fresh job pops with 0), but the loop
 *     compared it alone to the budget, so a job ran one time more than allowed;
 *   - `jobs[].retry.max` was compiled into the manifest and never read;
 *   - a job declared only in module.json was "unknown", and a job with a
 *     constructor dependency could not be built.
 */
#[CoversClass(WorkerLoop::class)]
final class WorkerLoopLifecycleTest extends TestCase
{
    private string $root;
    private ?string $previousBase = null;
    private ?string $previousProject = null;

    protected function setUp(): void
    {
        $this->root = sys_get_temp_dir() . '/hkm-worker-lifecycle-' . bin2hex(random_bytes(6));
        mkdir($this->root . '/var/cache/manifests', 0775, true);

        $this->previousBase    = Paths::base();
        $this->previousProject = Paths::project();
        Paths::setBase($this->root);
        Paths::setProject($this->root);

        FlakyJob::$runs   = 0;
        FlakyJob::$failed = 0;
        GreetingJob::$greeted = [];
    }

    protected function tearDown(): void
    {
        Paths::setBase((string) $this->previousBase);
        Paths::setProject($this->previousProject);

        foreach (glob($this->root . '/var/cache/manifests/*') ?: [] as $file) {
            @unlink($file);
        }
        @rmdir($this->root . '/var/cache/manifests');
        @rmdir($this->root . '/var/cache');
        @rmdir($this->root . '/var');
        @rmdir($this->root);
    }

    // ── Exhaustion dead-letters ─────────────────────────────────────────────

    public function test_a_job_failing_on_its_last_attempt_is_failed_not_acked(): void
    {
        $queue = $this->drain(new LifecycleQueue([self::payload(FlakyJob::class, attempts: 2, max: 3)]));

        self::assertSame(['fail'], $queue->calls, 'out of attempts means the dead-letter store, not deletion');
        self::assertSame(1, FlakyJob::$failed, 'the failed() hook still runs first');
        self::assertInstanceOf(\RuntimeException::class, $queue->reasons[0]);
        self::assertSame('flaky', $queue->reasons[0]->getMessage(), 'the job\'s own error is the reason');
    }

    public function test_a_job_with_attempts_left_is_released(): void
    {
        $queue = $this->drain(new LifecycleQueue([self::payload(FlakyJob::class, attempts: 1, max: 3)]));

        self::assertSame(['release'], $queue->calls);
        self::assertSame(0, FlakyJob::$failed);
    }

    public function test_a_job_runs_exactly_max_attempts_times(): void
    {
        $queue = new LifecycleQueue([self::payload(FlakyJob::class, attempts: 0, max: 3)], requeue: true);

        $this->drain($queue, iterations: 10);

        self::assertSame(3, FlakyJob::$runs, 'max 3 means three runs, not four');
        self::assertSame(['release', 'release', 'fail'], $queue->calls);
    }

    public function test_the_declared_retry_max_overrides_the_envelope(): void
    {
        $this->writeJobManifest([
            FlakyJob::class => ['handler' => FlakyJob::class, 'retry' => ['max' => 1, 'base' => 0, 'strategy' => 'fixed']],
        ]);

        $queue = $this->drain(new LifecycleQueue([self::payload(FlakyJob::class, attempts: 0, max: 5)]));

        self::assertSame(['fail'], $queue->calls, 'retry.max: 1 allows one run, whatever the producer put on the envelope');
    }

    public function test_puller_mode_treats_an_exhausted_job_as_done(): void
    {
        $pending = [self::payload(FlakyJob::class, attempts: 2, max: 3)];

        $loop = new WorkerLoop(new CoreContainer(), ErrorPipeline::notifiers([]), new WorkerPipeline());
        $loop->run(static function () use (&$pending): ?JobPayload {
            return array_shift($pending);
        }, maxIterations: 1);

        self::assertSame(1, FlakyJob::$failed);
    }

    // ── Finding and building the job ────────────────────────────────────────

    public function test_a_job_declared_only_in_module_json_resolves_through_its_handler(): void
    {
        $this->writeJobManifest([
            'greetings.send' => ['handler' => GreetingJob::class],
        ]);

        $queue = $this->drain(new LifecycleQueue([self::payload('greetings.send', attempts: 0, max: 3)]));

        self::assertSame(['ack'], $queue->calls);
        self::assertSame(['hello, ada'], GreetingJob::$greeted, 'the handler ran, so it was not "unknown"');
    }

    public function test_a_job_is_autowired(): void
    {
        // GreetingJob needs a Greeter in its constructor, and nothing binds it.
        $queue = $this->drain(new LifecycleQueue([self::payload(GreetingJob::class, attempts: 0, max: 3)]));

        self::assertSame(['ack'], $queue->calls);
        self::assertSame(['hello, ada'], GreetingJob::$greeted);
    }

    public function test_an_unknown_job_is_still_skipped_and_acked(): void
    {
        $queue = $this->drain(new LifecycleQueue([self::payload('nobody.handles.this', attempts: 0, max: 3)]));

        self::assertSame(['ack'], $queue->calls);
    }

    // ── Helpers ─────────────────────────────────────────────────────────────

    private static function payload(string $job, int $attempts, int $max): JobPayload
    {
        return new JobPayload(
            jobId:       'job-' . bin2hex(random_bytes(3)),
            jobClass:    $job,
            data:        ['name' => 'ada'],
            queue:       'default',
            attempts:    $attempts,
            maxAttempts: $max,
            enqueuedAt:  new \DateTimeImmutable('@1700000000'),
            signature:   '',
        );
    }

    /** @param array<string, array<string, mixed>> $jobs */
    private function writeJobManifest(array $jobs): void
    {
        file_put_contents(
            $this->root . '/var/cache/manifests/job-manifest.php',
            '<?php return ' . var_export($jobs, true) . ';',
        );
    }

    private function drain(LifecycleQueue $queue, int $iterations = 1): LifecycleQueue
    {
        $core = new CoreContainer();
        $core->instance(QueuePort::class, $queue);

        $loop = new WorkerLoop($core, ErrorPipeline::notifiers([]), new WorkerPipeline());
        $loop->run(maxIterations: $iterations);

        return $queue;
    }
}

/** A queue that records each verb, and can hand a released job straight back. */
final class LifecycleQueue implements QueuePort
{
    /** @var list<string> */
    public array $calls = [];

    /** @var list<?\Throwable> */
    public array $reasons = [];

    /** @param list<JobPayload> $pending */
    public function __construct(private array $pending = [], private readonly bool $requeue = false) {}

    public function push(string $jobClass, array $payload, string $queue = 'default', int $delay = 0): string { return 'id'; }
    public function later(int $seconds, string $jobClass, array $payload, string $queue = 'default'): string { return 'id'; }
    public function size(string $queue = 'default'): int { return count($this->pending); }

    public function pop(string $queue = 'default'): ?JobPayload
    {
        return array_shift($this->pending);
    }

    public function ack(JobPayload $payload): void { $this->calls[] = 'ack'; }

    public function release(JobPayload $payload, int $delay = 0): void
    {
        $this->calls[] = 'release';

        if ($this->requeue) {
            // What a real driver does: the same job, one attempt further on.
            $this->pending[] = new JobPayload(
                jobId:       $payload->jobId(),
                jobClass:    $payload->jobClass(),
                data:        $payload->data(),
                queue:       $payload->queue(),
                attempts:    $payload->attempts() + 1,
                maxAttempts: $payload->maxAttempts(),
                enqueuedAt:  $payload->enqueuedAt(),
                signature:   $payload->signature(),
            );
        }
    }

    public function fail(JobPayload $payload, ?\Throwable $reason = null): void
    {
        $this->calls[]   = 'fail';
        $this->reasons[] = $reason;
    }
}

final class FlakyJob implements JobContract
{
    public static int $runs = 0;
    public static int $failed = 0;

    public function handle(JobPayload $payload): JobResult
    {
        self::$runs++;

        throw new \RuntimeException('flaky');
    }

    public function failed(JobPayload $payload, \Throwable $e): void
    {
        self::$failed++;
    }
}

final class Greeter
{
    public function greet(string $name): string
    {
        return "hello, {$name}";
    }
}

final class GreetingJob implements JobContract
{
    /** @var list<string> */
    public static array $greeted = [];

    public function __construct(private readonly Greeter $greeter) {}

    public function handle(JobPayload $payload): JobResult
    {
        self::$greeted[] = $this->greeter->greet((string) $payload->data()['name']);

        return JobResult::success();
    }

    public function failed(JobPayload $payload, \Throwable $e): void {}
}
