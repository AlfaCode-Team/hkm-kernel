<?php

declare(strict_types=1);

namespace Examples\Events\Tests;

use AlfacodeTeam\PhpServicePlatform\Kernel\Events\DomainEventCollector;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;
use Examples\Events\{NotifyBilling, PatientRegistered, Provider};
use Examples\Support\ExampleTestCase;
use Project\Infrastructure\PdoDatabase;

final class EventsTest extends ExampleTestCase
{
    private PdoDatabase $sqlite;

    protected function setUp(): void
    {
        if (!extension_loaded('pdo_sqlite')) {
            self::markTestSkipped('pdo_sqlite is not installed.');
        }

        parent::setUp();

        $this->sqlite = new PdoDatabase('sqlite::memory:');
        $this->boot(modules: [Provider::class], ports: [DatabasePort::class => $this->sqlite]);
    }

    /**
     * One event, two listeners: the exact subscriber (welcome mail) and the
     * wildcard one (audit). The welcome listener's WelcomeMailer is bound only in
     * the module's register() — the bus found it in the request's container.
     */
    public function test_an_event_reaches_its_exact_and_its_wildcard_listeners(): void
    {
        $this->postJson('/patients', ['name' => 'Ada'])
            ->assertCreated()
            ->assertJsonFragment(['undelivered' => []]);

        self::assertSame(['mail.welcome'], $this->queue->pushed('mail'));
        self::assertSame(['patient.registered'], $this->auditedEvents());
    }

    public function test_a_failing_listener_is_reported_and_does_not_stop_the_others(): void
    {
        $id = $this->postJson('/patients', ['name' => 'Grace'])->json()['patient']['id'];

        // NotifyBilling throws (billing is down). dispatch() caught it, kept
        // going, and returned it — so the caller knows it was not delivered.
        $this->post("/patients/{$id}/discharge")
            ->assertOk()
            ->assertJsonFragment(['undelivered' => [NotifyBilling::class]]);

        // The wildcard listener, which runs after it, still saw the event.
        self::assertSame(['patient.registered', 'patient.discharged'], $this->auditedEvents());
        // And the write itself was committed: listeners run after the commit.
        self::assertSame(1, (int) $this->sqlite->queryOne('SELECT discharged FROM patients WHERE id = ?', [$id])['discharged']);
    }

    public function test_an_exact_subscription_only_hears_its_own_event(): void
    {
        $id = $this->postJson('/patients', ['name' => 'Alan'])->json()['patient']['id'];
        $this->post("/patients/{$id}/discharge");

        self::assertSame(['mail.welcome'], $this->queue->pushed('mail'), 'no welcome mail for a discharge');
    }

    /** The transaction failed, so the collected event was discarded: nobody heard of it. */
    public function test_a_rolled_back_write_publishes_no_event(): void
    {
        $this->postJson('/patients', ['name' => str_repeat('x', 41)]) // breaks the CHECK
            ->assertUnprocessable()
            ->assertErrorCode('service.patients');

        self::assertSame(0, (int) $this->sqlite->queryOne('SELECT COUNT(*) AS n FROM patients')['n']);
        self::assertSame([], $this->auditedEvents());
        self::assertSame([], $this->queue->pushed('mail'));
    }

    public function test_the_activity_route_shows_what_the_listeners_did(): void
    {
        $this->postJson('/patients', ['name' => 'Ada']);

        $this->get('/patients/activity')->assertOk()->assertExactJson([
            'audit'         => ['patient.registered'],
            'welcomeQueued' => 1,
        ]);
    }

    public function test_a_missing_patient_is_404(): void
    {
        $this->post('/patients/999/discharge')->assertNotFound();
    }

    /** The collector on its own: hold until release(), drop on discard(). */
    public function test_the_collector_holds_events_until_released_or_discarded(): void
    {
        $collector = new DomainEventCollector();

        $collector->beginCollection();
        $collector->collect(new PatientRegistered(1, 'Ada'));
        self::assertSame(1, $collector->count());
        self::assertCount(1, $collector->release());

        $collector->beginCollection();
        $collector->collect(new PatientRegistered(2, 'Bob'));
        $collector->discard();
        self::assertSame([], $collector->release());

        // Outside beginCollection() an event has no transaction to wait for.
        $this->expectException(\LogicException::class);
        $collector->collect(new PatientRegistered(3, 'Cy'));
    }

    /** @return list<string> */
    private function auditedEvents(): array
    {
        return array_column($this->sqlite->query('SELECT event FROM audit_log ORDER BY id'), 'event');
    }
}
