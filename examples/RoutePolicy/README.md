# Route policy

The project decides which plugin routes are exposed, without forking the
plugin.

**What it shows**

Two modules stand in for installed plugins: `Mail` (status, send, three demo
pages) and `Reports`. The project then:

- disables one route: `withRoutePolicy(['GET /mail/demo/send'])`;
- disables a subtree: `'GET /mail/demo/*'` (the stem included, and any demo
  page a future plugin version adds). Method-specific: `'GET /mail/*'` keeps
  `POST /mail/send`;
- disables a whole module by its domain: `'example.reports'`;
- or allow-lists instead: `withRouteAllowPolicy(['GET /mail/status', 'example.reports'])`
  drops every plugin route not named. Allow and disable compose.
- A disable spec that matches nothing (a typo) fails the boot with
  `BootFailureException`; an allow spec naming an absent plugin does not.
- Project routes (`withRoutes`) are never filtered.

**Why it matters:** a plugin install can publish routes nobody reviewed. The
project hides what it does not want in one line, and keeps upgrading the
plugin instead of maintaining a fork.

## Files

| File | Role |
|---|---|
| `Mail/`, `Reports/` | The "plugins": module.json, Provider, controller |
| `Http/HealthController.php` | A project route, untouched by policies |
| `proj.json`, `app/` | The runnable project (hides `GET /mail/demo/*`) |
| `tests/RoutePolicyTest.php` | Each policy form, checked over the whole route surface |

## Run it

```sh
hkm run examples/RoutePolicy
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/RoutePolicy/app/public examples/RoutePolicy/app/public/index.php
```

Then:

```sh
curl http://127.0.0.1:8000/mail/status         # 200: exposed
curl -i http://127.0.0.1:8000/mail/demo        # 404: disabled by GET /mail/demo/*
curl -i -X POST http://127.0.0.1:8000/mail/send # 202: a GET policy leaves POST alone
curl http://127.0.0.1:8000/reports             # 200
curl http://127.0.0.1:8000/health              # 200: the project's own route
```

Edit the `configure:` line in `app/bootstrap/app.php` to try the other forms.

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter RoutePolicy
```
