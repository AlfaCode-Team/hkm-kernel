<?php

declare(strict_types=1);

namespace Examples\Scheduling\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Scheduling\{CronExpression, ScheduledTask, Scheduler};
use Examples\Scheduling\Provider;
use Examples\Support\ExampleTestCase;

/**
 * Every moment is an explicit DateTimeImmutable, never the wall clock, so the
 * same assertions hold whenever and wherever the test runs.
 *
 * reports.nightly is "0 2 * * *" in Africa/Nairobi (UTC+3, no DST): 02:00 in
 * Nairobi is 23:00 UTC the day before.
 */
final class SchedulingTest extends ExampleTestCase
{
    private Scheduler $scheduler;

    protected function setUp(): void
    {
        parent::setUp();

        $kernel = $this->boot(modules: [Provider::class]);

        // The Scheduler is a kernel service, read from the compiled schedule[].
        $this->scheduler = $kernel->container()->make(Scheduler::class);
    }

    public function test_module_json_schedule_compiles_to_tasks(): void
    {
        $tasks = [];
        foreach ($this->scheduler->tasks() as $task) {
            $tasks[$task->name] = $task;
        }

        self::assertSame(['reports.nightly', 'sessions.prune'], array_keys($tasks));
        self::assertSame(ScheduledTask::KIND_JOB, $tasks['reports.nightly']->kind);
        self::assertSame('Africa/Nairobi', $tasks['reports.nightly']->timezone);
        self::assertTrue($tasks['reports.nightly']->withoutOverlapping);
        self::assertSame(ScheduledTask::KIND_COMMAND, $tasks['sessions.prune']->kind);
        self::assertSame('sessions:prune --older-than=30', $tasks['sessions.prune']->target);
    }

    public function test_due_follows_each_tasks_own_timezone(): void
    {
        self::assertSame(['reports.nightly', 'sessions.prune'], $this->dueAt('2026-01-05 23:00'));

        // 02:00 UTC is 05:00 in Nairobi: only the hourly task.
        self::assertSame(['sessions.prune'], $this->dueAt('2026-01-06 02:00'));

        self::assertSame([], $this->dueAt('2026-01-05 23:30'));
    }

    public function test_run_queues_the_job_and_runs_the_command(): void
    {
        $results = $this->scheduler->run($this->utc('2026-01-05 23:00'));

        self::assertSame(['queued', 'ran'], array_column($results, 'outcome'));

        // The job task went onto the queue port, with its declared payload.
        self::assertSame(['reports.nightly'], $this->queue->pushed('reports'));
        self::assertSame(['format' => 'pdf'], $this->queue->queues['reports'][0]['payload']);

        // The command ran through the CLI pipeline, with its option.
        self::assertSame(1, $this->cache->get('example.prune.runs'));
        self::assertSame('30', $this->cache->get('example.prune.days'));
    }

    /**
     * withoutOverlapping: the first run took a lock for expiresAfter (an hour)
     * and keeps it — the queued work may still be running. A second scheduler
     * (another server, say) asking in that hour is refused.
     */
    public function test_an_overlapping_run_is_skipped_while_the_lock_is_held(): void
    {
        $this->scheduler->run($this->utc('2026-01-05 23:00'));

        $second = $this->scheduler->run($this->utc('2026-01-05 23:00'));

        self::assertSame(['task' => 'reports.nightly', 'outcome' => 'skipped', 'detail' => 'a previous run still holds the lock'], $second[0]);
        self::assertSame(['reports.nightly'], $this->queue->pushed('reports'), 'queued once, not twice');
        self::assertSame('ran', $second[1]['outcome'], 'the unguarded task is unaffected');
    }

    public function test_cron_expressions_parse_and_validate(): void
    {
        self::assertTrue(CronExpression::isValid('*/15 9-17 * * mon-fri'));
        self::assertTrue(CronExpression::isValid('@daily'));
        self::assertFalse(CronExpression::isValid('0 0 * *'), 'four fields');
        self::assertFalse(CronExpression::isValid('0 0 0 * * *'), 'seconds are not supported');
        self::assertFalse(CronExpression::isValid('61 * * * *'));

        $workHours = CronExpression::parse('*/15 9-17 * * mon-fri');
        self::assertTrue($workHours->dueAt($this->utc('2026-01-05 09:45')));  // a Monday
        self::assertFalse($workHours->dueAt($this->utc('2026-01-05 09:50')));
        self::assertFalse($workHours->dueAt($this->utc('2026-01-10 09:45'))); // a Saturday
    }

    public function test_the_routes_show_due_tasks_and_run_them(): void
    {
        $tasks = $this->get('/schedule?at=2026-01-06T02:00:00Z')->assertOk()->json()['tasks'];
        self::assertSame([false, true], array_column($tasks, 'due'));

        $results = $this->post('/schedule/run?at=2026-01-05T23:00:00Z')->assertOk()->json()['results'];
        self::assertSame(['queued', 'ran'], array_column($results, 'outcome'));

        $this->get('/schedule/cron?expr=@hourly&at=2026-01-05T23:00:00Z')->assertExactJson(['expr' => '@hourly', 'valid' => true, 'due' => true]);
        $this->get('/schedule/cron?expr=nonsense')->assertJsonFragment(['valid' => false]);
    }

    /** @return list<string> */
    private function dueAt(string $utc): array
    {
        return array_map(static fn(ScheduledTask $t): string => $t->name, $this->scheduler->due($this->utc($utc)));
    }

    private function utc(string $moment): \DateTimeImmutable
    {
        return new \DateTimeImmutable($moment, new \DateTimeZone('UTC'));
    }
}
