# Events — announced only after the data is committed

A patients module that publishes `patient.registered` and `patient.discharged`
on the kernel's `EventBus`, using the transaction shape the kernel's service
guide prescribes: domain events are **collected** inside the transaction and
**dispatched** only after the commit.

**Benefit:** modules react to each other without calling each other, an event
can never announce data that was rolled back, and one broken listener neither
stops the others nor goes unnoticed.

## What it shows

- `EventBus::subscribe()` in `Provider::boot()` — an exact name, and
  `EventBus::ALL` (the audit trail hears every event without knowing the names).
- Listeners are **not bound by name**: the bus autowires them from the request's
  module container, where `register()` bound the interfaces they need
  (`WelcomeMailer`, `BillingClient`).
- `dispatch()` isolates listeners and **returns the failures**: `NotifyBilling`
  throws (billing is "down"), the audit listener after it still runs, and the
  response lists the undelivered listener.
- `DomainEventCollector` + `TransactionManager`: `beginCollection()` → `begin()`
  → write + `collect()` → `commit()` → `release()` and dispatch; on failure
  `rollback()` + `discard()`. The kernel provides these request-scoped services;
  wiring them together is the service's job (nothing dispatches automatically).

## Files

| File | What it shows |
|---|---|
| `module.json` | `POST /patients`, `POST /patients/{id}/discharge`, `GET /patients/activity`; `emits[]` |
| `Provider.php` | `register()`: the service and the listeners' dependencies; `boot()`: the subscriptions |
| `PatientService.php` | collect inside the transaction, discard on rollback, dispatch after commit |
| `PatientDomainEvent.php`, `PatientRegistered.php`, `PatientDischarged.php` | domain events (`DomainEventContract`) |
| `PatientEvent.php` | the integration event (`IntegrationEventContract`: name, version, primitive payload) |
| `SendWelcomeMessage.php`, `NotifyBilling.php`, `AuditTrail.php` | the three listeners (exact, exact-and-failing, wildcard) |
| `WelcomeMailer.php`, `QueuedWelcomeMailer.php`, `BillingClient.php`, `UnreachableBillingClient.php` | listener dependencies |
| `PatientsSchema.php` | creates the tables on first use |
| `proj.json`, `app/` , `example.json` | the runnable project and its smoke requests |
| `Tests/EventsTest.php` | every point above, on an in-memory SQLite database |

## Run it

```bash
hkm run examples/Events
# or, without the hkm launcher:
php -S 127.0.0.1:8000 -t examples/Events/app/public examples/Events/app/public/index.php
```

```bash
curl -X POST localhost:8000/patients -H "Content-Type: application/json" -d "{\"name\":\"Ada\"}"
curl -X POST localhost:8000/patients/1/discharge     # "undelivered": [NotifyBilling]
# 41+ characters breaks the CHECK: rolled back, so no event at all
curl -X POST localhost:8000/patients -H "Content-Type: application/json" \
     -d "{\"name\":\"a name that is far too long for the forty character limit\"}"
curl localhost:8000/patients/activity                # audit trail + queued welcome mails
```

Data lives in `examples/Events/var/` (SQLite file and file queue); delete it to
start over.

## Test

```bash
php vendor/bin/phpunit --testsuite Examples --filter Events
```

Needs `pdo_sqlite` (the test is skipped without it).
