<?php

declare(strict_types=1);

namespace Examples\Events;

use AlfacodeTeam\PhpServicePlatform\Kernel\Database\TransactionManager;
use AlfacodeTeam\PhpServicePlatform\Kernel\Events\{DomainEventCollector, EventBus};
use AlfacodeTeam\PhpServicePlatform\Kernel\Exceptions\ServiceException;
use AlfacodeTeam\PhpServicePlatform\Kernel\Ports\DatabasePort;

/**
 * The kernel's transaction-and-events shape:
 *
 *   collector->beginCollection(); tx->begin();
 *   try { write; collect domain events; commit }
 *   catch { rollback; collector->discard(); throw }
 *   dispatch the collected events — ONLY here, after the commit.
 *
 * The kernel gives the parts (all request-scoped); the service wires them. So an
 * event can never announce data that was rolled back.
 */
final class PatientService
{
    public function __construct(
        private readonly DatabasePort $db,
        private readonly TransactionManager $transaction,
        private readonly DomainEventCollector $collector,
        private readonly EventBus $bus,
    ) {}

    /** @return array{patient: array<string, mixed>, undelivered: list<string>} */
    public function register(string $name): array
    {
        $id = $this->inTransaction('patient.register.failed', function () use ($name): int {
            $this->db->execute('INSERT INTO patients (name) VALUES (:name)', ['name' => $name]);
            $id = (int) $this->db->lastInsertId();

            $this->collector->collect(new PatientRegistered($id, $name));

            return $id;
        });

        return ['patient' => ['id' => $id, 'name' => $name], 'undelivered' => $this->publish()];
    }

    /** @return array{patient: array<string, mixed>, undelivered: list<string>}|null null: no such patient */
    public function discharge(int $id): ?array
    {
        $patient = $this->db->queryOne('SELECT id, name FROM patients WHERE id = :id', ['id' => $id]);
        if ($patient === null) {
            return null;
        }

        $this->inTransaction('patient.discharge.failed', function () use ($id, $patient): void {
            $this->db->execute('UPDATE patients SET discharged = 1 WHERE id = :id', ['id' => $id]);
            $this->collector->collect(new PatientDischarged($id, (string) $patient['name']));
        });

        return ['patient' => ['id' => $id, 'name' => $patient['name'], 'discharged' => true], 'undelivered' => $this->publish()];
    }

    /**
     * @template T
     * @param \Closure(): T $work
     * @return T
     */
    private function inTransaction(string $code, \Closure $work): mixed
    {
        $this->collector->beginCollection();
        $this->transaction->begin();

        try {
            $result = $work();
            $this->transaction->commit();

            return $result;
        } catch (\Throwable $e) {
            $this->transaction->rollback();
            $this->collector->discard(); // no event for a write that never happened

            throw new ServiceException($code, layer: 'service.patients', previous: $e);
        }
    }

    /**
     * Turn the committed domain events into integration events and dispatch
     * them. dispatch() isolates listeners — one failing never stops the others —
     * and RETURNS the failures, so the caller can tell "delivered" from "not".
     *
     * @return list<string> the listener classes that failed
     */
    private function publish(): array
    {
        $failed = [];

        foreach ($this->collector->release() as $event) {
            if ($event instanceof PatientDomainEvent) {
                $failed = [...$failed, ...array_keys($this->bus->dispatch($event->toIntegrationEvent()))];
            }
        }

        return $failed;
    }
}
