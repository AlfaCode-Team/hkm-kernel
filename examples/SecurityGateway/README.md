# SecurityGateway — custom security layers

Every HTTP request passes the **SecurityGateway** before the router loads any
module. This example writes two layers of its own: an API-key layer that
resolves *who* the caller is, and a role layer that decides *what* they may do.

**Benefit:** a denied request costs one header check — no module is registered,
no controller built, no query run — and every allowed request carries an
`Identity` whose tenant scopes the data, so tenants cannot see each other's rows.

## What it shows

- `SecurityLayerContract` — `check(Request): SecurityVerdict`, never throws.
- `SecurityVerdict::allowWithIdentity()` to attach an `Identity`; `deny(401|403, reason)`.
- Layer chaining: the first denial short-circuits; an identity resolved by an
  earlier layer is visible to the next (`RequireRoleLayer` reads `$request->identity()`).
- The denial envelope: `{"error": {"code": "security.denied", "message", "requestId"}}`.
- A denied request loads **zero** modules (`Provider::register()` never runs).
- The identity reaches the controller, and `InvoiceRepository` scopes every
  query by `$identity->tenantId` (multi-tenant isolation).
- The kernel **refuses to boot** with no security layer at all.

## Files

| File | Role |
|---|---|
| `ApiKeyLayer.php` | authentication: `X-Api-Key` → `Identity`, else 401 |
| `RequireRoleLayer.php` | authorisation: paths under a prefix need a role, else 403 |
| `Provider.php`, `module.json` | the `invoices` module (`/invoices`, `/invoices/whoami`, `/invoices/admin/report`) |
| `InvoiceController.php` | reads the identity; never chooses a tenant |
| `InvoiceRepository.php` | every query carries `tenant_id = :tenant` from the identity |
| `Tests/SecurityGatewayTest.php` | boots a real kernel and proves each point above |

Wiring (the runnable version is `app/bootstrap/app.php`):

```php
Kernel::configure()
    ->withModules([Examples\SecurityGateway\Provider::class])
    ->withSecurity([
        new ApiKeyLayer(['key-acme-alice' => Identity::asUser('alice', 'acme')]),
        new RequireRoleLayer('/invoices/admin', 'admin'),   // after authentication
    ]);
```

## Run

```sh
php vendor/bin/phpunit --testsuite Examples --filter SecurityGateway
```

## Run it

```sh
hkm run examples/SecurityGateway
# or
php -S 127.0.0.1:8000 -t examples/SecurityGateway/app/public examples/SecurityGateway/app/public/index.php
```

It uses a SQLite file at `var/app.sqlite`, seeded with one invoice per tenant.
The demo keys are in `app/bootstrap/app.php`.

```sh
curl -i http://127.0.0.1:8000/invoices                                              # 401 API key missing.
curl -i -H "X-Api-Key: demo-key-acme-alice" http://127.0.0.1:8000/invoices          # 200, acme's invoice only
curl -i -H "X-Api-Key: demo-key-globex-bob" http://127.0.0.1:8000/invoices          # 200, globex's invoice only
curl -i -H "X-Api-Key: demo-key-acme-alice" http://127.0.0.1:8000/invoices/whoami
curl -i -H "X-Api-Key: demo-key-acme-alice" http://127.0.0.1:8000/invoices/admin/report   # 403
curl -i -H "X-Api-Key: demo-key-acme-admin" http://127.0.0.1:8000/invoices/admin/report   # 200
```
