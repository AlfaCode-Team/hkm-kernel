# Examples

30 small projects, one kernel feature each. Every one is:

- **a project you can run**: `hkm run examples/<Name>` and open it in a browser
  or with curl. It uses real local adapters (a SQLite file, a file cache and a
  file queue inside its own `var/`), so nothing needs installing beyond PHP
  8.4 with `pdo_sqlite`;
- **a test suite** that boots a real kernel and proves what the README claims;
- **checked on Linux, macOS and Windows** in CI, both by its tests and by
  starting it with `php -S` and sending the requests listed in its
  `example.json`.

Start with **HelloModule**, then follow the table in order or jump to the
feature you need.

## Run one

From the kernel's root folder:

```sh
hkm run examples/HelloModule
# or with PHP alone:
php -S 127.0.0.1:8000 -t examples/HelloModule/app/public examples/HelloModule/app/public/index.php
```

Each example's README lists the curl commands to try. To start again from
nothing, delete the example's `var/` folder.

## Test them

```sh
php vendor/bin/phpunit --testsuite Examples                     # all of them
php vendor/bin/phpunit --testsuite Examples --filter Routing    # one
php vendor/bin/phpunit --filter ServeExamplesTest               # serve each one over real HTTP
```

`Config` and `Servers` also match other examples' tests; filter them by
namespace: `--filter 'Examples\\Config\\'`.

## The examples

### Modules and routing

| Example | What it shows | Why it matters | Tests |
|---|---|---|---|
| [HelloModule](HelloModule) | The smallest module: `module.json`, a Provider, a controller, a typed route | A module is loaded only for its own routes | 4 |
| [ModuleGraph](ModuleGraph) | Contracts between modules, `requires`, internal bindings, boot-time graph checks | A request pays only for the modules it uses; cycles and duplicates fail at boot | 10 |
| [Container](Container) | Lazy core services, the per-request module container, optional dependencies | Nothing leaks between requests, which is what makes long-running servers safe | 7 |
| [Routing](Routing) | Typed parameters, optional and path parameters, static over dynamic, HEAD, 405, trailing slashes | Input shape is checked once, in `module.json`, before your code runs | 16 |
| [RouteGroups](RouteGroups) | Nested prefixes and names, merged filters, exact / wildcard / subdomain hosts | One project can serve several brands or an admin area | 10 |
| [ProjectRoutes](ProjectRoutes) | Project routes that load no module, `requires`, overriding a module's route | Project glue costs nothing it does not use | 7 |
| [RoutePolicy](RoutePolicy) | Disabling and allow-listing plugin routes from the project | Never fork a plugin to hide an endpoint | 10 |
| [NamedUrls](NamedUrls) | URLs from route names, absolute URLs, signed and expiring links | Moving a route never breaks a link | 11 |

### The request pipeline

| Example | What it shows | Why it matters | Tests |
|---|---|---|---|
| [HooksAndFilters](HooksAndFilters) | Pipeline hooks in three slots, route filters with arguments, strict filters | Cross-cutting behaviour without touching the kernel or every controller | 8 |
| [RouteLabels](RouteLabels) | `audit`, `metric` and `emits` declared on the route | Auditing and metering are declared, not hand-written per controller | 6 |
| [ErrorHandling](ErrorHandling) | Exceptions to status codes, one error envelope, a custom notifier | No try/catch or error JSON in your code; clients get one shape | 10 |
| [Observability](Observability) | Request metrics labelled by route template, tracing, correlation ids | Every request is measured, including denied and unmatched ones | 9 |

### Security

| Example | What it shows | Why it matters | Tests |
|---|---|---|---|
| [SecurityGateway](SecurityGateway) | Custom layers, identities, roles, tenant-scoped data | A denied request loads no module and touches no database | 8 |
| [JwtAuth](JwtAuth) | A JWT bearer-token layer built on `firebase/php-jwt` | Every bad token is refused at the gateway with 401 | 9 |
| [Csrf](Csrf) | `CsrfTokenLayer`: header and form tokens, expiry, exempt paths | Cross-site form posts are refused with 403 before any module runs | 8 |
| [Waf](Waf) | `WafLayer`: injection, traversal and scanner probes, monitor mode, custom rules, bans | Attacks are refused before routing; repeat offenders are banned | 8 |

### Data and background work

| Example | What it shows | Why it matters | Tests |
|---|---|---|---|
| [SqliteNotes](SqliteNotes) | A CRUD module on a real database, transactions, rollback, upsert | The module knows only `DatabasePort`, so the database can change | 9 |
| [Migrations](Migrations) | `let-migrate`: run, status, batches, rollback | The schema is versioned beside the code that uses it | 8 |
| [Events](Events) | The event bus, wildcard listeners, events released only after commit | Modules react to each other without calling each other | 7 |
| [Jobs](Jobs) | Queued jobs, the worker loop, retry and backoff, signed payloads | Slow work never holds a web request open | 6 |
| [FileQueue](FileQueue) | The file-based queue adapter, attempts, dead letters, a worker script | A queue with no server to install | 9 |
| [Scheduling](Scheduling) | Cron tasks in `module.json`, time zones, overlap locks | One crontab line drives every module's tasks | 6 |
| [CliCommands](CliCommands) | Module commands, arguments, options, exit codes | A module brings its own operational tooling | 8 |

### Infrastructure and helpers

| Example | What it shows | Why it matters | Tests |
|---|---|---|---|
| [CacheAndLocks](CacheAndLocks) | `CachePort` on files and in memory, locks, `remember`, counters | Code depends on the port, so the adapter can change | 21 |
| [Config](Config) | Module and project config merged, env validation at boot | A missing variable stops the boot with every problem listed | 6 |
| [OpenApiSpec](OpenApiSpec) | An OpenAPI 3.1 document generated from the routes | The spec cannot drift from the routing | 5 |
| [PoolsAndBreaker](PoolsAndBreaker) | Connection pools and circuit breakers | A dead dependency costs a fast refusal instead of a slow timeout | 10 |
| [Servers](Servers) | Long-running servers declared in `module.json`, with limits | Servers are listed without loading their classes | 6 |
| [Daemons](Daemons) | Pinned daemon downloads, config rendering, systemd and launchd units | The checksum is reviewed with the module; a tampered download is refused | 12 |
| [SupportHelpers](SupportHelpers) | `Collection`, `Arr`, `Str`, entities, casting, hydration | Plain helpers that work anywhere, with no container | 12 |

## How an example is built

```
examples/<Name>/
├── README.md              what it shows, why, how to run it
├── module.json            the module: identity, routes, jobs, config…
├── Provider.php           how the module's services are built
├── …                      controllers, services, layers
├── proj.json              makes the folder a project for `hkm run`
├── app/bootstrap/app.php  the application: modules, ports, security
├── app/public/index.php   the front controller
├── example.json           requests the serve test sends, with the expected answers
└── Tests/                 PHPUnit tests that boot a real kernel
```

`Support/` holds what they share: `ExampleApp` (builds and serves an example),
`ExampleTestCase` (the test bench, on top of `tests/Feature/Support`), and
`ServeExamplesTest` (serves every example over real HTTP).

The examples use development defaults that a real project must not keep: a
fixed `APP_KEY`, demo API keys and a demo token route. Each README says which.
