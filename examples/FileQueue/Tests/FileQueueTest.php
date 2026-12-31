<?php

declare(strict_types=1);

namespace Examples\FileQueue\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Pipelines\Worker\JobPayload;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\QueuePort;
use Examples\FileQueue\Outbox;
use Examples\FileQueue\Provider;
use Examples\Support\ExampleTestCase;
use Project\Infrastructure\FileQueue;

/**
 * QueuePort through FileQueue: a queue that is just files, so a web request
 * can push and a separate worker process can pop — no Redis to run a worker.
 */
final class FileQueueTest extends ExampleTestCase
{
    private FileQueue $files;

    protected function setUp(): void
    {
        parent::setUp();

        $this->files  = new FileQueue($this->path('var/queue'));
    }

    // ── The port, by hand ────────────────────────────────────────────────────

    public function test_push_pop_ack_is_fifo_and_typed(): void
    {
        $first  = $this->files->push('receipts.send', ['to' => 'a@example.test']);
        $this->files->push('receipts.send', ['to' => 'b@example.test']);

        self::assertSame(2, $this->files->size());

        $job = $this->files->pop();
        self::assertInstanceOf(JobPayload::class, $job);
        self::assertSame($first, $job->jobId(), 'first in, first out');
        self::assertSame('receipts.send', $job->jobClass());
        self::assertSame(['to' => 'a@example.test'], $job->data());
        self::assertSame(0, $job->attempts());

        // pop() RESERVES: the job is off the queue before it runs, so a second
        // worker cannot take it too. ack() confirms it is done.
        self::assertSame(1, $this->files->size());
        $this->files->ack($job);
        self::assertSame(1, $this->files->size());
    }

    public function test_a_later_job_waits_until_it_is_due(): void
    {
        $this->files->later(3600, 'receipts.send', ['to' => 'tomorrow@example.test']);

        self::assertSame(1, $this->files->size(), 'size() counts delayed jobs too');
        self::assertNull($this->files->pop(), 'but pop() will not hand it out early');
    }

    public function test_queues_are_separate(): void
    {
        $this->files->push('receipts.send', ['to' => 'x@example.test'], queue: 'emails');

        self::assertSame(0, $this->files->size());
        self::assertSame(1, $this->files->size('emails'));
        self::assertNotNull($this->files->pop('emails'));
    }

    /**
     * release() puts a job back with attempts + 1; the payload carries
     * maxAttempts, so any consumer can tell when to stop retrying.
     */
    public function test_release_counts_attempts_until_max_then_fail_dead_letters(): void
    {
        $queue = new FileQueue($this->path('var/queue'), defaultMaxAttempts: 2);
        $queue->push('receipts.send', ['to' => 'c@example.test']);

        $job = $queue->pop();
        self::assertSame(0, $job->attempts());
        self::assertSame(2, $job->maxAttempts());
        self::assertFalse($job->hasExceededMaxAttempts());
        $queue->release($job);

        $job = $queue->pop();
        self::assertSame(1, $job->attempts());
        $queue->release($job);

        $job = $queue->pop();
        self::assertSame(2, $job->attempts());
        self::assertTrue($job->hasExceededMaxAttempts(), 'out of attempts');

        // fail() never drops a job: it lands on "<queue>.failed" for an operator.
        $queue->fail($job, new \RuntimeException('mailbox full'));

        self::assertSame(0, $queue->size());
        self::assertSame(1, $queue->size('default.failed'));
        self::assertSame('c@example.test', $queue->pop('default.failed')?->data()['to']);
    }

    public function test_a_released_job_with_a_delay_is_held_back(): void
    {
        $this->files->push('receipts.send', ['to' => 'd@example.test']);
        $this->files->release($this->files->pop(), delay: 3600);

        self::assertSame(1, $this->files->size());
        self::assertNull($this->files->pop());
    }

    // ── The kernel worker over the same queue ────────────────────────────────

    /**
     * Port mode: the worker pops from whatever QueuePort is bound, resolves
     * the job NAME to its class, builds the module's container for it, runs
     * it, and acks. maxIterations keeps the loop finite for a test.
     */
    public function test_the_kernel_worker_runs_a_job_and_acks_it(): void
    {
        $kernel = $this->boot(modules: [Provider::class], ports: [QueuePort::class => $this->files]);

        $this->files->push('receipts.send', ['to' => 'ada@example.test']);
        $this->files->push('receipts.send', ['to' => 'bob@example.test']);

        $kernel->workerLoop()->run(maxIterations: 2);

        self::assertSame(['ada@example.test', 'bob@example.test'], (new Outbox($this->cache))->sent());
        self::assertSame(0, $this->files->size(), 'acked: nothing comes back');
    }

    /**
     * A throwing job is not lost: the worker releases it with one more attempt
     * and the backoff its module.json declared (fixed, 1s), so it is back on
     * the queue but not due yet.
     */
    public function test_a_failing_job_is_released_for_a_later_retry(): void
    {
        $kernel = $this->boot(modules: [Provider::class], ports: [QueuePort::class => $this->files]);

        $id = $this->files->push('receipts.flaky', ['order' => 7]);

        $kernel->workerLoop()->run(maxIterations: 1);

        self::assertSame(1, $this->files->size(), 'released, not dropped');
        self::assertSame([], (new Outbox($this->cache))->abandoned(), 'attempts are left, so failed() has not run');
        self::assertNull($this->files->pop(), 'held back by the declared 1s backoff');

        // The retry is the same job, with the attempt counted. Wait past the
        // 1s backoff instead of reaching into the file.
        sleep(2);
        $again = $this->files->pop();
        self::assertSame($id, $again?->jobId());
        self::assertSame(1, $again->attempts());
    }

    /**
     * On its last run (receipts.flaky declares a retry block, so retry.max is
     * 3) the worker calls the job's failed() hook and dead-letters it: the job
     * is moved to "<queue>.failed", not retried and not deleted.
     */
    public function test_an_exhausted_job_runs_its_failed_hook_and_is_dead_lettered(): void
    {
        $kernel = $this->boot(modules: [Provider::class], ports: [QueuePort::class => $this->files]);

        $id = $this->files->push('receipts.flaky', ['order' => 8]);

        // Two earlier runs failed: release() twice by hand, with no delay.
        $this->files->release($this->files->pop());
        $this->files->release($this->files->pop());

        $kernel->workerLoop()->run(maxIterations: 1);

        self::assertSame([$id], (new Outbox($this->cache))->abandoned());
        self::assertSame(0, $this->files->size(), 'not retried');
        self::assertSame($id, $this->files->pop('default.failed')?->jobId(), 'kept for an operator');
    }

    /** The web side only queues (202 at once); the worker does the work later. */
    public function test_requests_queue_and_the_worker_drains(): void
    {
        $kernel = $this->boot(modules: [Provider::class], ports: [QueuePort::class => $this->files]);

        $this->post('/receipts?to=ada@example.test')->assertStatus(202);
        $this->get('/receipts')->assertOk()->assertJsonFragment(['waiting' => 1, 'sent' => []]);

        $kernel->workerLoop()->run(maxIterations: 1);

        $this->get('/receipts')->assertOk()->assertJsonFragment(['waiting' => 0, 'sent' => ['ada@example.test']]);
    }
}
