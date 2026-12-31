<?php

declare(strict_types=1);

namespace Examples\Scheduling;

use AlfacodeTeam\PhpServicePlatform\Kernel\Http\{Request, Response};
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\{CachePort, QueuePort};
use AlfacodeTeam\PhpServicePlatform\Kernel\Scheduling\{CronExpression, ScheduledTask, Scheduler};

/**
 * The scheduler over HTTP, so the example can be explored with curl. In
 * production one crontab line runs `hkm schedule:run` every minute instead.
 *
 * Every route takes ?at=<ISO time> — the moment to evaluate — so the answers
 * are reproducible; without it, now (UTC).
 */
final class ScheduleController
{
    public function __construct(
        private readonly Scheduler $scheduler,
        private readonly QueuePort $queue,
        private readonly CachePort $cache,
    ) {}

    public function index(Request $request): Response
    {
        $at  = $this->moment($request);
        $due = array_map(static fn(ScheduledTask $t): string => $t->name, $this->scheduler->due($at));

        return Response::json([
            'at'    => $at->format(\DATE_ATOM),
            'tasks' => array_map(static fn(ScheduledTask $t): array => [
                'name'     => $t->name,
                'at'       => $t->cron->expression,
                'timezone' => $t->timezone ?: 'UTC',
                'kind'     => $t->kind,
                'target'   => $t->target,
                'due'      => in_array($t->name, $due, true),
            ], $this->scheduler->tasks()),
            'queuedReports' => $this->queue->size('reports'),
            'pruneRuns'     => (int) ($this->cache->get('example.prune.runs') ?? 0),
        ]);
    }

    /** Dispatch what is due at ?at= : jobs are queued, commands run. */
    public function run(Request $request): Response
    {
        $at = $this->moment($request);

        return Response::json(['at' => $at->format(\DATE_ATOM), 'results' => $this->scheduler->run($at)]);
    }

    /** ?expr=… — is it a valid cron expression, and is it due at ?at= ? */
    public function cron(Request $request): Response
    {
        $expression = $request->string('expr');

        if (!CronExpression::isValid($expression)) {
            return Response::json(['expr' => $expression, 'valid' => false]);
        }

        return Response::json([
            'expr'  => $expression,
            'valid' => true,
            'due'   => CronExpression::parse($expression)->dueAt($this->moment($request)),
        ]);
    }

    private function moment(Request $request): \DateTimeImmutable
    {
        $at = $request->string('at');

        try {
            return new \DateTimeImmutable($at !== '' ? $at : 'now', new \DateTimeZone('UTC'));
        } catch (\Exception) {
            return new \DateTimeImmutable('now', new \DateTimeZone('UTC'));
        }
    }
}
