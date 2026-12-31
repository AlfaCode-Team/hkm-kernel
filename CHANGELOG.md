# Changelog

All notable changes to the AlfacodeTeam PhpServicePlatform (Sentinel) kernel are
documented here. The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.25.1] - 2026-12-31

Bugs the examples found.

### Fixed

- **A job out of attempts is dead-lettered, not deleted.** On its last attempt
  the worker ran the job's `failed()` hook and then ACKED it, so
  `QueuePort::fail()` (FileQueue's `<queue>.failed`) only ever received payloads
  with a bad signature. It now gets the exhausted job too, with the job's own
  error as the reason. Puller mode is unchanged: the job is done once
  `failed()` has run.
- **A job runs `max` times, not `max + 1`.** `attempts` counts earlier runs (a
  fresh job pops with 0, as `QueuePort` says), but the worker compared it alone
  to the budget, so a FileQueue job with 3 attempts ran 4 times.
- **`jobs[].retry.max` is honoured.** It was compiled into the job manifest and
  never read; the envelope's `maxAttempts` was used instead. A declared
  `retry.max` now wins; a job the manifest does not know keeps the envelope's.
- **A job declared only in `module.json` runs.** The worker resolved a job name
  through `WorkerPipeline` alone and skipped anything else as "Unknown job";
  it now falls back to the `handler` the manifest declares.
- **Jobs are autowired.** A job not bound in the container was built with
  `new $class()`, so any constructor dependency was a fatal error. Jobs are now
  built by the module's container, like controllers.
- **`TracerPort` and `MetricsPort` can always be injected.** With no adapter
  bound the kernel used no-ops for its own spans and counters but did not bind
  them, so a controller that type-hinted either got a 500. `NullTracer` and
  `NullMetrics` are now bound by default.
- **`Collection` reads a field named like a PHP function.** `groupBy('date')`,
  `sum('count')`, `avg`, `min`, `max` and `contains` treated any callable string
  as a callback and called the function. A string is now always a key; pass a
  closure to compute one.
- **`Str::slug()` lowercases non-ASCII letters** (`Über` → `über`).
- **let-migrate `pending()` works on a fresh database** (module bumped to
  AlfaCode-Team/Let-Migrate#11). It read the tracking table before creating
  it, so asking what would run before anything had run failed.
- Docs: the service, module and repository guides named `IntegrationEventBus`
  and `Kernel\Auth\Identity`, which do not exist (`EventBus`,
  `Kernel\Security\Identity`); the testing guide's fake bus could not implement
  a final class and now records events on a real bus. The `RouteSpecGenerator`
  docblock no longer claims `num` is documented by a pattern.

## [1.25.0] - 2026-12-31

### Added

- **`examples/`: 30 runnable projects, one kernel feature each.** Modules,
  the container, routing, route groups and hosts, project routes, route
  policy, named and signed URLs, hooks and filters, route labels, error
  handling, observability, security layers, JWT, CSRF, the WAF, SQLite, migrations,
  events, jobs, the file queue, scheduling, CLI commands, cache and locks,
  config, OpenAPI, pools and circuit breakers, servers, daemons and the
  support helpers. Each is a project you can run (`hkm run examples/<Name>`,
  real local adapters in its own `var/`), a README saying what the feature is
  for, and tests that boot a real kernel: 285 tests, plus a serve test that
  starts every example with `php -S` and checks the requests its
  `example.json` lists. Start at `examples/README.md`.
- **The PHP suite runs on macOS and Windows in CI**, not only Linux: a new
  `PHPUnit (macos-15)` / `PHPUnit (windows-2022)` job runs everything,
  examples included. Windows installs with Composer from the same lock,
  because ppkg declines `install` there.

### Fixed

- **`Process::exists()` found nothing on Windows.** It never tried the
  PATHEXT suffixes, so `tar` (which is `tar.exe` there) was reported missing
  and a daemon install refused before checking its checksum.
- **`Process::run()` could not start anything on Windows.** It opened
  `/dev/null` for the child's stdin; Windows' null device is `NUL`.
- Four tests that only passed on Linux now pass on Windows too: a path
  compared with `/` (compiled paths are native), a fixture built with
  `2>/dev/null` under cmd.exe, and two `error_log` assertions that PHPUnit's
  own error-log capture took over on Windows (it switches itself off on
  Linux, where `tmpfile()` is unlinked at once). Two daemon tests that run a
  `#!/bin/sh` script and assert POSIX file modes are now marked POSIX-only.
## [1.24.3] - 2026-12-31

### Fixed

- **`hkm upgrade` works on Windows.** It downloaded to `/tmp\hkm-kernel-….zip`:
  the scratch folder came from `TMPDIR`, which Windows does not set, and fell
  back to `/tmp`, which Windows does not have. curl could not open the file and
  every upgrade stopped at "download failed". The scratch folder is now `%TMP%`,
  then `%TEMP%`, the order Windows itself uses.
- **On Windows, `hkm upgrade` installs the update.** It used to stop after the
  download and ask for the zip to be extracted and `install.bat` run by hand,
  which beside an `.msi` install leaves two kernels. It now downloads the
  release's `.msi` and starts Windows Installer for the scope that is installed
  (per-user, or `ALLUSERS=1` for everyone). The package's MajorUpgrade replaces
  the old version in place: same folder, same PATH, one entry in Add or Remove
  Programs. The installer is started without waiting, because `hkm.exe` is one
  of the files it replaces and Windows cannot overwrite a running program. A
  progress window shows it finishing; the log is written beside the download.

## [1.24.2] - 2026-12-30

### Changed

- **`composer/composer` is out of `require-dev`.** It had been there since the
  first `composer.json` and nothing ever used it: no first-party file imports
  the `Composer\` namespace, and the one reference in the tree —
  `\Composer\Autoload\ClassLoader` in `hkm ground serve` — comes from the
  GENERATED `vendor/composer/ClassLoader.php`, which ppkg embeds and writes
  itself. The two packages that name `composer/composer` (`aws/aws-sdk-php`,
  `composer/metadata-minifier`) name it in their own `require-dev`, which is
  never installed transitively. Dropping it takes 13 dev packages out of the
  lock.
- **`phpunit/phpunit` moved from `13.2.x-dev` to `^13.5`.** Upstream deleted the
  `13.2.x` branch, so the old constraint pointed at a dev snapshot that can no
  longer be fetched — the lock could be read but never rebuilt. The suite runs
  on the released 13.5.7.

### Fixed

- **Two tests had been asserting a warning through PHPUnit's output buffer**,
  which `error_log()` has never actually reached: under the CLI SAPI it goes to
  stderr. PHPUnit 13.2 swept it into the buffer anyway; 13.5 gives `error_log()`
  its own capture, whose only assertion is "it was called". The two tests that
  asserted the refusal's TEXT therefore broke, and — worse, because it was
  silent — the two that asserted its ABSENCE had become vacuous. They now point
  the `error_log` ini at a file of their own and read it back, so all four
  assert what their comments claim, on any PHPUnit.

## [1.24.1] - 2026-12-30

### Changed

- **Composer is gone on Linux, macOS and FreeBSD; the kernel resolves PHP
  dependencies with ppkg there. Windows still installs with Composer** — see the
  exception below, which is deliberate and documented rather than overlooked.
  `composer.json` and `composer.lock` are **unchanged** — ppkg reads Composer's
  own manifest and lock, so this swaps the program, not the format. A plain
  `composer install` still works for anyone who has Composer and prefers it;
  nothing in the kernel, its CI, its installers or its launcher runs or requires
  it any more.

  What moved:

  - **CI.** `composer validate|install|audit` became `ppkg validate|install|audit`
    across `ci.yml`, `php-analysis.yml` and `release.yml`, with a new
    `tools/ci/setup-ppkg.sh` that downloads the release pinned in
    `tools/.ppkg-version` and **verifies it against the release's `SHA256SUMS`
    before extracting**, refusing rather than falling back to an unverified copy.
    `setup-php` now installs `tools: none` everywhere; the bundle jobs had been
    installing Composer for nothing, since `bundle.sh` ships no `vendor/`.
  - **The launcher no longer spawns anything.** `hkm new`, `hkm install`,
    `hkm module add`, `hkm upgrade` and `hkm plugins install` used to
    `std.process.spawn` a `composer` found on `PATH`, degrading to a warning when
    there was none. ppkg is already compiled INTO `hkm` (`tools/build.zig`
    imports `modules/hkm-ppkg/src/root.zig`), so the new `tools/src/lib/pkg.zig`
    calls it **in-process**. Two consequences: a freshly installed bundle can
    scaffold and resolve with nothing else present, and `hkm install` and
    `hkm ppkg install` are now the same code on the same manifest rather than two
    resolvers that could disagree about one lock file.
  - **Installers.** `install-kernel.sh` fetches a checksum-verified `ppkg`
    instead of bootstrapping `composer.phar`. `ppkg` is native and needs no PHP
    at all, so it runs *before* php.ini is configured.
  - **Packaging.** The Debian `Recommends` drops `composer`; the Homebrew formula
    drops `depends_on "composer"`; the MSI adds `ppkg\` to PATH beside
    `composer\`. Uninstall removes `composer.phar`, `composer\` and `ppkg\`.

  **Windows is the exception, and it is not a small one.** `install.bat` and the
  MSI's `setup-runtime.ps1` still do the dependency install with **Composer**.
  They fetch and verify `ppkg` too — its read-only commands work, and `hkm ppkg`
  should be the build this kernel was tested against — but the resolve is
  Composer's there.

  ppkg's install path *is* implemented for Windows: `.bat` launchers beside
  `vendor/bin/*`, `config.bin-compat` for all four values, `scripts` through
  `cmd.exe`, `;` in `PATH`, the project root resolved through ntdll. But it has
  never been EXECUTED on Windows. ppkg's own `compat` finding says exactly that
  and says to use Composer for `install` and `update` on that machine. This
  release first ignored it; the MSI job's install then failed, and said nothing
  about why, because the script discarded ppkg's output. Both halves are fixed:
  the resolve is Composer's again, and **every line the resolver prints now lands
  in `%TEMP%\hkm-kernel-setup.log`**, the file the failure message points at and
  the one CI uploads. So the `composer.phar` bootstrap problem — the phar needing
  `ext-zip` and `ext-openssl` merely to unpack itself — is **still unsolved on
  Windows**, and stays that way until somebody runs ppkg's install path on a real
  Windows machine.
  - **`hkm doctor` no longer probes for composer.** The resolver is part of the
    binary, so it cannot be absent, and reporting a tool the kernel does not use
    would send people to install it for no reason.

  **What ppkg still does differently** is declared in its own README and in
  `docs/COMPOSER-PARITY.md` rather than summarised from memory here. Three gaps
  that this swap depended on were closed in ppkg before the swap shipped — a path
  package's pinned version surviving a re-lock, offline mode, and `validate`'s
  manifest checks — and the bundled submodule carries all three.

- **`--offline` works again, on both surfaces.** `hkm module add --offline` and
  `module:add --offline` set `COMPOSER_DISABLE_NETWORK=1` for the resolve
  instead of refusing it. ppkg reads that variable in `fetch.applyNetworkEnv`,
  from `cli.run`, before any command is dispatched — the same place and the same
  PHP truthiness rule Composer uses in `HttpDownloader::__construct` — so it is
  in force for `update` like every other command. It stops REQUESTS, not work:
  the cache is consulted before the transport, so a warm cache resolves and
  installs, and a package with nothing cached for it is refused *with the
  variable named* rather than reported as a network fault.

  The launcher reaches it through `pkg.zig`, which puts the variable into the
  environment it hands to the embedded package manager and **restores it
  afterwards**, so one offline call cannot leave a later ppkg call in the same
  process offline with nothing to say where the setting came from. The PHP
  command passes it through `Shell::run`, which merges into `getenv()` rather
  than replacing it, so the child keeps `PATH`.

  Two tests, each verified by mutation: the environment is left as it was found,
  and the flag actually reaches ppkg — observed by pointing `update` at a
  directory with no project, since `applyNetworkEnv` has already run by the time
  the missing manifest aborts the command. No network and no fixture.

- **ppkg moves to the build that closes the three kernel-blocking gaps.**
  Re-locking a manifest with path repositories keeps each path package's pinned
  version instead of guessing one — the kernel's own manifest was losing five
  pins to that guess. Offline mode exists. And `ppkg validate` now reports what
  `composer validate` reports, sentence for sentence, including the structure
  that is in none of Composer's documentation: `ValidateCommand` builds its three
  problem lists and only then constructs the Composer instance, so a fault the
  LAX schema refuses throws and the lists are discarded unprinted (exit 1), while
  a fault only the STRICT schema refuses becomes a publish error (exit 2).
  Exactly three faults are publish errors. The CI gate is no longer weaker than
  the one it replaced.

### Added

- **The launcher honours `--raw`.** `prompt.setPlain` in
  `tools/src/lib/prompt.zig`, wired to `report`'s new `undecorate` sink member,
  so `hkm ppkg list --raw` and `hkm ppkg help <cmd> --raw` print the same lines
  with no gutter, no corners and no colour — what a script capturing them
  expects, and what Composer's `--raw` gives. Without the member the flag was
  parsed by the package and then dropped by this host: a flag that silently does
  nothing.
- **The sink is now a named function with a test behind it.**
  `prompt.sink()` replaces the struct literal that was written inline in
  `main()`, and `test "the launcher's sink covers every field report defines"`
  fails if any member is left at its no-op default. That is how `--raw` went
  missing: adding a member to `report.Sink` is not a build error here, and a
  host that ignores it fails only at runtime, quietly. Verified by mutation —
  removing `.undecorate` turns the step red.

## [1.24.0] - 2026-12-23

### Changed

- **`hkm ppkg init` is `composer init`.** The bundled package manager moves to
  ppkg v0.5.0, where `init` stopped being a one-shot writer — `--name`
  required, no questions, a refusal to overwrite — and became the command
  people already have in their fingers: interactive by default, Composer's
  questions in Composer's order, `--name` and `--author` guessed the way
  Composer guesses them, the full option set including `--repository`, and the
  same refusals with the same messages and exit statuses. `-n` takes every
  default. Checked against `composer init` 2.11.4 both ways — 48
  non-interactive invocations diffed byte-for-byte, and the guided flow driven
  through a real pty. See that release's changelog for the whole list and for
  the two differences kept on purpose.

### Added

- **The launcher can ask a question on the package manager's behalf.**
  `prompt.ask` in `tools/src/lib/prompt.zig`, wired to `report`'s new `ask`
  sink member in `main.zig`, so `hkm ppkg init` renders Composer's questions in
  hkm's own style. Without it every one of them would have taken its default in
  silence, which is what `-n` means and not what somebody at a terminal asked
  for. Whether there is anybody to ask is decided by stdin being a TERMINAL —
  the rule Composer follows, and therefore the one a script that pipes into it
  is already relying on.

## [1.24.0] - 2026-12-23

### Changed

- **`hkm ppkg init` is `composer init`.** The bundled package manager moves to
  ppkg v0.5.0, where `init` stopped being a one-shot writer — `--name`
  required, no questions, a refusal to overwrite — and became the command
  people already have in their fingers: interactive by default, Composer's
  questions in Composer's order, `--name` and `--author` guessed the way
  Composer guesses them, the full option set including `--repository`, and the
  same refusals with the same messages and exit statuses. `-n` takes every
  default. Checked against `composer init` 2.11.4 both ways — 48
  non-interactive invocations diffed byte-for-byte, and the guided flow driven
  through a real pty. See that release's changelog for the whole list and for
  the two differences kept on purpose.

### Added

- **The launcher can ask a question on the package manager's behalf.**
  `prompt.ask` in `tools/src/lib/prompt.zig`, wired to `report`'s new `ask`
  sink member in `main.zig`, so `hkm ppkg init` renders Composer's questions in
  hkm's own style. Without it every one of them would have taken its default in
  silence, which is what `-n` means and not what somebody at a terminal asked
  for. Whether there is anybody to ask is decided by stdin being a TERMINAL —
  the rule Composer follows, and therefore the one a script that pipes into it
  is already relying on.

## [1.23.0] - 2026-12-22

### Added

- **The device-sync engine is in the repository.** `tools/src/sync/` — the CRDT
  fold, hybrid logical clocks, the line protocol, the WebSocket and HTTP
  transports, the store, the server and the edge — together with the `hkm sync`
  command and the C ABI in `capi.zig`. It had been built in a working tree and
  never committed.

  `include/hkmsync.h` is that ABI, and it lands with the engine because it is
  the authority the bindings are written against: `capi.zig` asserts at TEST
  time that every `export fn` it declares appears in the header, and reads the
  header to do it. Until now neither file was tracked, so on a fresh clone the
  one check that keeps the ABI and its implementation in step could not run.

  `ci/check-test-manifest.sh` now performs the directory walk that catches a
  source file missing from `src/tests.zig`. That check was a shell snippet in a
  comment; a file absent from the manifest still compiles and simply stops
  being tested.

  The scenario drivers under `test/sync-{feature,manual,tutorial}/` run against
  a real engine. Their `work/` output is not tracked — 79 MB of realms,
  replicas and reports, rewritten on every run.

- **`--json` for `hkm doctor` and `hkm list`.** `hkm doctor` is the command
  another program most wants to read — a deploy gate, a provisioning script, a
  CI job — and box drawing is not an interface. Every line now goes through one
  writer: human mode prints exactly what it printed before, and `--json` emits
  the same findings as data.

- **The Zig unit suite runs on each host OS in CI.** The cross-compile job
  proves the launcher builds for every target; it cannot prove the tests pass,
  because a cross-compiled test binary does not run on the build host. The sync
  engine makes that gap matter: it talks to the filesystem and to sockets,
  which is exactly where Linux and macOS part company.

### Changed

- **The sync SDKs are four repositories of their own**, no longer
  `tools/sdk/`: `hkm-sync-csharp`, `hkm-sync-js`, `hkm-sync-kotlin` and
  `hkm-sync-php`. The kernel keeps the engine and the header; the clients ship
  on their own ecosystems' cadences. The C# binding carries a committed copy of
  `hkmsync.h` and its CI fails when that copy and the kernel's differ, so the
  header stays one file with one owner.

- **`hkm ppkg` is v0.4.0.** A `path` repository's `options` were parsed and then
  dropped, so `symlink`, `relative`, `reference` and `versions` had no effect.
  All four are read now, and the version a path package receives follows the
  same four sources Composer uses, including `COMPOSER_ROOT_VERSION` and the
  branch of the enclosing git working copy. Its `plugin-api-version` tracks
  Composer 2.11.

- **Zig is pinned to 0.17.1, a release, in place of a dev snapshot.**
  `tools/.zig-version` named `0.17.0-dev.657+2faf8debf`; a dev snapshot is not
  fetchable for long and not reproducible at all.

- **A new project gets one PSR-4 root, not two.** The scaffold registered both
  `App\` and the project's own studly namespace for the same `src/`, so every
  class had two valid names and no rule said which to use.

- **One copy of the project template.** `tools/src/templates/` duplicated
  everything under `templates/`, and the two had drifted — 25 of 107 files no
  longer matched. The copy under `tools/src/` is gone.

- **The documentation site pins Vite 6.** Ten advisories against `vite` and
  `esbuild` sit in `website/`, the worst of them an RCE through the dev server,
  and no stable VitePress reaches a patched release: 1.6.4 asks for
  `vite ^5.4.14` and every fix landed in 6.x. An `overrides` block takes
  vite 6.4.6 and esbuild 0.25.12. The generated site is unchanged — all 71
  pages and 163 assets byte-identical once content hashes are normalised.

### Fixed

- **PHP's own `\DomainException` is a 422, not a 500.** The Domain layer may
  import nothing outside `Domain/`, so PHP's built-in is the only exception a
  conforming domain layer can throw, and the documentation already promised
  `DomainException → 422 → info`. The kernel did not keep that promise:
  `FrameworkException` extends `\RuntimeException` and PHP's extends
  `\LogicException`, so the two are disjoint and the classifier — which named
  only the kernel's — let the built-in fall through to `default`, at severity
  CRITICAL and status 500, with the message replaced by "An internal error
  occurred" whenever `APP_DEBUG` was off.

  Both consequences were live. Ordinary refusals paged somebody, and a day of
  them buried the real faults; and the sentence a domain rule exists to say was
  visible in development and gone in production. It is now named on the same
  terms as the kernel's own: 422, severity info, message returned under the code
  `domain_rule`. `ERROR_STATUS_LEGACY=1` restores the 1.17 mapping.

- **187 tests in the sync engine were never compiled, so never run.**
  `src/sync/root.zig` is the engine's test aggregator and `src/tests.zig`
  reaches the engine through it, on the stated grounds that the root
  "references every one of its files". It did not: `blob`, `capi`, `cloud`,
  `discovery`, `edge`, `notify`, `query` and `seq` were named by no aggregator,
  and Zig analyses a file only when something references it — so `zig build
  test` reported a green suite that had never seen them.
  `ci/check-test-manifest.sh` did not catch it either, because it treats a
  directory as covered once that directory's `root.zig` is in the manifest, and
  nothing checked whether the root names its neighbours.

  `capi.zig` is the costly one: its "every exported function in this file is
  declared in the header" test reads `include/hkmsync.h` and is the only thing
  holding the C ABI and its implementation together. Removing a declaration
  from the header now fails it by name, and did nothing before. The engine
  suite goes from 199 tests to 386; all pass.

- **An unknown flag is refused rather than ignored.** `hkm new`, `ui`,
  `install`, `module` and `plugins` accepted any flag they did not recognise
  and carried on, which turns a typo into the opposite of what was asked:
  `hkm ui clean` deletes generated mirrors, `hkm plugins` runs migrations, and
  `--dryrun` for `--dry-run` was a real run of the most destructive path. Each
  command now declares the flags it takes and names the one it rejects.

- **`hkm new .` no longer names the project ".".** The name defaulted to the
  last path component, and scaffolding into the directory you are standing in
  is the usual way to call it — so `"name": "."` reached `proj.json`.

- **A leak found at teardown reaches the exit code.** `defer _ = long.deinit()`
  discarded the allocator's verdict, so the inspector could report unfreed
  memory and the process still exit 0 — the one case it exists to catch.

- **Documentation that described code the kernel does not have.** Three pages
  documented absent behaviour, four fenced blocks tagged `php` were not PHP, the
  `hkm ppkg` page described v0.1.0 and contradicted the tool, and
  `module.json`'s `documentation` key accepts an array as well as a string.

## [1.22.8] - 2026-12-22

### Fixed

- **`hkm run --swoole` no longer says "OpenSwoole" when it runs Swoole.**
  `app/swoole/index.php` runs on either extension (and on Windows only Swoole
  exists), so the start-up lines now say "Swoole". The help text and the `-i`
  picker say "Swoole / OpenSwoole".
- **`hkm doctor` names the config file that really pins the userdata dir.**
  "pinned by" was always `~/.config/hkm/config.env`. It is now the file that
  was read, which on Windows is `%LOCALAPPDATA%\HKM\config.env`.

## [1.22.7] - 2026-12-22

### Added

- **`app/swoole/index.php` runs on native Windows.** Swoole's Windows build
  (which the installers add since 1.22.6) has no multi-process
  `Swoole\Http\Server`: there is no `fork()`. When that class is missing but
  `Swoole\Coroutine\Http\Server` is there, the entry point now boots the
  kernel once and serves with the coroutine server instead. It is one process,
  so `HKM_WORKERS`, `SWOOLE_DISPATCH_MODE`, `SWOOLE_MAX_REQUEST` and
  `SWOOLE_DAEMONIZE` do not apply. Requests go through the kernel one at a
  time, as in a single classic worker with coroutines off, unless
  `SWOOLE_COROUTINE=true`. Both servers share one request handler, so they
  answer identically. `hkm doctor` on Windows now describes this, instead of
  sending you to WSL or Docker.

  `Swoole\Coroutine\run()` turns on every runtime hook by default, and on
  Windows the file hook makes `file_put_contents(..., LOCK_EX)` fail with
  "Permission denied", which broke the kernel's manifest cache at boot. The
  coroutine server keeps hooks at `SWOOLE_HOOK_FLAGS` (default 0), as the
  classic server does; leave `SWOOLE_HOOK_FILE` out of that mask on Windows.

  A project made before 1.22.7 keeps its old `app/swoole/index.php`: copy the
  new one from the kernel's `templates/app/swoole/index.php` (replacing
  `{{PROJECT_NAME}}`) to use this.

## [1.22.6] - 2026-12-22

### Added

- **The Windows `.msi` asks who to install for.** After the licence page a new
  page offers **Just me** (the default: `%LOCALAPPDATA%\Programs\HKM`, the user
  PATH, no admin rights) or **Everyone on this computer** (`C:\Program
  Files\HKM`, the machine PATH, a UAC prompt). Those are the two folders `hkm
  doctor` already called the user and the system install. The package is now
  dual-purpose (`Scope="perUserOrMachine"`): PATH, `HKM_PHP_BIN` and the setup
  step (run as LocalSystem for "everyone") follow the choice. Silently, `/qn`
  is "just me" and `ALLUSERS=1 /qn` is "everyone". An existing per-user
  install is upgraded in place, as before.
- **The Windows installers add swoole.** `install-php-check.php --swoole`
  downloads `php_swoole.dll` built for that exact PHP from PHP's Windows PECL
  builds, as `--redis` does for redis, and puts the libraries in that zip
  (`brotlienc.dll`) next to `php.exe`. Swoole builds for native Windows since
  6.x (OpenSwoole does not), but that build has only the coroutine server, not
  the multi-process `Swoole\Http\Server` that `app/swoole/index.php` starts:
  `hkm doctor` now says so, instead of "not on native Windows".
  `HKM_SKIP_SWOOLE=1` skips the download.

### Changed

- **Windows keeps hkm's config and project registry in `%LOCALAPPDATA%\HKM`.**
  They were in Linux-style folders in the home folder:
  `%USERPROFILE%\.config\hkm\config.env` and, after `hkm-config check`,
  `%USERPROFILE%\.local\share\hkm`. They are now
  `%LOCALAPPDATA%\HKM\config.env` and `%LOCALAPPDATA%\HKM\data\`, outside the
  program folder so an uninstall never touches them. The first `hkm` or
  `hkm-config` run of 1.22.6 moves an existing config there, and moves
  `projects.json` and `platform.json` with it when the registry was at the old
  default. An explicit `XDG_CONFIG_HOME` / `XDG_DATA_HOME` still wins. `hkm
  uninstall` uses the same definitions, so it keeps exactly those folders.

### CI

- The pull-request MSI check installs the `.msi` both ways, "just me" and
  "everyone", through `.github/scripts/msi-scope-test.ps1`: each checks the
  folder, PATH, `HKM_PHP_BIN`, `hkm doctor` and every extension (now including
  swoole), then uninstalls and checks nothing is left.

## [1.22.5] - 2026-12-22

### Added

- **The Windows installers turn on the optional PHP extensions too.** The
  `.msi` and `install.bat` enabled only what the kernel requires, so
  `hkm doctor` listed gd, intl, sodium, opcache and redis as absent on a fresh
  install. `install-php-check.php` now turns on gd, intl, sodium and
  `zend_extension=opcache` (all shipped in the official PHP zip) and, with the
  new `--redis` step, downloads `php_redis.dll` built for that exact PHP from
  PHP's Windows PECL builds, proves it loads in a fresh process, and backs it
  out if it does not. That step never fails an install (`HKM_SKIP_REDIS=1`
  skips it). An upgrade turns them on in an existing install's `php.ini` too.
- `hkm doctor` says swoole and openswoole are not available on native Windows
  (use WSL or Docker) instead of listing them as merely absent.

### Fixed

- **`hkm doctor` showed Linux install paths on Windows**: `/opt/hkm-kernel` as
  the system scope and "(no HOME — user scope unresolvable)" as the user one,
  on a machine whose `.msi` install was working. Windows now has its own
  layout: the user scope is `%LOCALAPPDATA%\Programs\HKM\hkm-kernel` (the
  `.msi`'s, `hkm.exe` beside it; `HKM_PREFIX` still moves it) and the system
  scope `%ProgramFiles%\HKM\hkm-kernel`. The home folder falls back to
  `%USERPROFILE%`, so `config.env` resolves too, and scope matching ignores
  case and slash direction. `hkm upgrade` and `hkm uninstall` use the same
  paths.

### CI

- **Every pull request now builds the Windows `.msi` and installs it.** The
  MSI used to be built only by the release, after a merge, where a failure
  stops the whole release. CI's new `Windows bundle` and `Windows MSI (build +
  install)` jobs build it the same way, install it silently on a Windows
  runner (so `setup-runtime.ps1` really downloads PHP, turns on the extensions
  and installs Composer), run `hkm --version` and `hkm doctor`, check the
  extensions are loaded, and uninstall it again.

## [1.22.4] - 2026-12-21

### Fixed

- **`hkm` output was garbled in a Windows console**: the banner's block
  letters, the `│ ┌ └` gutter and `→ ✓ ▲` came out as `ΓûêΓûê`, `Γöé` and the
  like. hkm writes UTF-8, and a Windows console decodes output with its OEM
  code page (437, 850, …). `hkm` and `hkm-config` now switch the console to
  UTF-8 for as long as they run — the PHP CLI they hand off to included — and
  put the original code page back on exit, since it belongs to the console
  window and would otherwise change every later program's output there. They
  also turn on ANSI processing for the console, and fall back to plain output
  where it cannot be turned on, instead of printing colour codes as text.
  (`tools/src/lib/winconsole.zig`)

## [1.22.3] - 2026-12-21

### Fixed

- **Every `hkm` command crashed in a Windows terminal without printing
  anything**, `hkm --version` included. The width of the terminal was read
  with the LINUX `ioctl` syscall on every OS; on Windows that raw syscall is an
  access violation (0xC0000005), and a release build dies from it silently.
  It only runs when stdout is a real terminal, which is why redirected output,
  CI and the test suite never reached it. The width now comes from
  `GetConsoleScreenBufferInfo` on Windows, libc `ioctl` on macOS and the BSDs,
  the syscall on Linux, and 80 columns anywhere it cannot be asked. The same
  bug affected macOS, where the raw Linux syscall is equally wrong.
- **`hkm plugins make migration` crashed on Windows and macOS** for the same
  reason: the migration's timestamp came from a raw Linux `clock_gettime`. It
  now reads the clock through `std.Io`.

## [1.22.2] - 2026-12-21

### Security

- **Locked dependencies moved past the advisories published on 2026-12-16**,
  which had turned `composer audit` red: `symfony/mime` and
  `symfony/http-foundation` 8.1.15 (still on the 8.1 line),
  `symfony/expression-language` 7.4.27, `guzzlehttp/guzzle` 7.19.1,
  `guzzlehttp/psr7` 2.13.8, `mtdowling/jmespath.php` 2.11.0, and (dev only)
  `composer/composer` 2.11.4. Only these and the dependencies they require
  were updated (`--minimal-changes`).

### Added

- **A Windows `.msi`** (`hkm-kernel-<v>-windows-x64.msi`), built by the new
  `build-windows-msi` release job from the same payload as the zip. Per-user, no
  admin: it installs into `%LOCALAPPDATA%\Programs\HKM`, downloads a private
  PHP 8.4 and Composer, writes `php.ini` with the extensions the kernel needs,
  runs `composer install`, and puts `hkm`, `php` and `composer` on the user
  `PATH` with `HKM_PHP_BIN` pointing at that PHP. Uninstall removes all of it
  except the project registry. Sources in `tools/windows/msi/`.

### Fixed

- **The Windows zip could not be installed.**
  - `composer install` always failed on Windows: the `post-install-cmd` hook
    was `git config core.hooksPath .githooks || true`, and `cmd.exe` has no
    `true`. The hook is now a `@php -r` one-liner that only runs in a git
    checkout.
  - `install.bat` shipped with LF line endings, ran `composer` (a `.bat`)
    without `call`, never checked for PHP, and left a fresh PHP zip with no
    `php.ini` — so openssl, curl, mbstring, fileinfo and zip were all off. It
    now checks PHP 8.4.1+, creates or fixes `php.ini` (`install-php-check.php`),
    stops with a clear message on every failure, pauses when double-clicked,
    and adds `hkm` to the user `PATH`. It ships with CRLF endings.
- **`hkm doctor` on Windows reported PHP, Composer and git as missing** and
  `hkm` as not on PATH. PATH was split on `:` — which cuts every `C:\...` entry
  in two — and names were never tried with the PATHEXT suffixes (`php.exe`,
  `composer.bat`). Both are fixed in `findOnPath`, `countOnPath` and
  `dirOnPath`, and the PATH advice no longer suggests a bash `export` there.

## [1.22.1] - 2026-11-14

### Fixed

- **`hkm` resolved the wrong git remote for forty first-party plugins.** A
  plugin's repo is `hkm-plugin-<slug>`, and the slug was the plugin FOLDER
  lower-cased with no hyphen — so every multi-word plugin had to be listed in
  `slug_overrides` in `tools/src/lib/plugin_registry.zig`. Six were listed.
  Checked against the organisation on 2026-11-14, **forty repositories were
  missing**: every `school-*`, every `loan-*`, and `accounting-ohada`,
  `legacy-passwords`, `locale-data`, `platform-console`, `platform-tasks`,
  `resource-tokens` and `upload-guard`. `hkm plugins install SchoolGrading`
  asked GitHub for `hkm-plugin-schoolgrading`, which does not exist.
  - The failure does not look like a missing repository. GitHub answers 404 for
    *private* as well as *absent*, so git falls back to asking for a **username
    and password for a repository that is public** — which is how `FileManager`
    was found, as an account prompt in the middle of an install.
  - The default is now inverted: `util.hyphenate()` derives the slug from the
    folder's case boundaries (`HttpClient` → `http-client`, `SchoolApiV1` →
    `school-api-v1`, a capital after a digit still starting a word), and the
    table carries only the exceptions. Measured over all 101 plugin
    repositories, the rule is right for 95; the six that were created as a
    single word — `ClamAv`, `MongoDb`, `OAuth2`, `SiteSEO`, `ViteManifest`,
    `WebSocket` — are listed. A new multi-word plugin now needs no edit here,
    which is the property the old arrangement lacked and the reason the list
    fell forty behind.
  - The six multi-word folders that were already listed **stay** listed, as
    aliases. They are what lets `hkm plugins install devtools` reach `DevTools`:
    without the entry it studly-cases to `Devtools`, and the install lands in a
    directory the PSR-4 autoloader cannot see.
  - Only the PascalCase spelling was ever affected. `hkm plugins install
    loan-cash` passes the typed string straight through and always worked; the
    folder name is what `install` uses once a plugin is on disk.

## [1.22.0] - 2026-11-13

Everything in this release came out of building a project from the templates,
following the documentation literally, and then measuring it: three SAPIs, five
frameworks, a load sweep to concurrency 200, a 42-check security battery and a
complete application exercising the transaction, event, job and view paths. The
numbers are in `README.md` under *Performance — measured*.

### Added

- **`SWOOLE_HOOK_FLAGS` and `SWOOLE_DISPATCH_MODE` in the Swoole entry point.**
  Both default to unset, so a project that does not opt in is unchanged.
  - `enable_coroutine` on its own changes **no** throughput: it runs the request
    inside a coroutine, but does not make a blocking call yield. Measured on a
    route that waits 50 ms with 4 workers — 76 req/s with coroutines off, 71–76
    with `SWOOLE_COROUTINE=true`, and **3,653 req/s at concurrency 200** once
    `SWOOLE_HOOK_FLAGS=2147483647` (`SWOOLE_HOOK_ALL`) is set, with p50
    unchanged at 52 ms because nothing queues. The hooks stay off by default and
    the entry point now states the three reasons: they cover socket I/O only (an
    SQLite workload gains nothing), a shared PDO or Redis handle is unsafe across
    coroutines, and process-global state becomes concurrently reachable
    mid-request.
  - Swoole's default `dispatch_mode = 2` pins a connection to a worker by hashing
    its fd. Probed with four keepalive connections against four workers, they
    landed on **two** of them and the server reached half its ceiling (38 of 78
    req/s); mode 3 reached 57, and the ceiling at concurrency 8 instead of 20.
    That is the ordinary case behind a reverse proxy, whose upstream pool is a
    handful of long-lived connections.

### Fixed

- **`hkm doctor` reported OPcache as missing on every machine.** PHP registers
  the extension as *Zend OPcache*, so `extension_loaded('opcache')` is always
  false. The check now normalises `get_loaded_extensions()`, and a loaded but
  disabled OPcache (`opcache.enable=0`) is reported as OFF rather than absent —
  a different problem with a different fix. Doctor is the single authority on
  whether a machine can run the kernel, and this was it being wrong about the
  setting that matters most in production.
- **`spec:generate` died on an uncaught exception** when two routes shared a
  controller method and declared no `name`: `operationId` falls back to
  `lcfirst(ShortClass).action`, so they collide. It now names both routes, prints
  the remedy (give the routes a `name`) and exits 1, so CI still fails.
- **The Swoole entry point refused to start on mainline `swoole`.** The file is
  written against the `OpenSwoole\…` names; the three classes it uses are now
  aliased when only `Swoole\…` is present — otherwise a machine whose
  `hkm doctor` had just reported a usable Swoole could not run the server.
- **A scaffolded project bound no `LoggerPort` in the core container**, so every
  kernel component that resolves a logger *before* any module registers degraded
  to silence: `WafLayer` through `PortAwareLayerContract`, the `EventBus` when a
  listener throws, and `ServerContext::info()`. A WAF in Monitor mode wrote
  nothing to read, which is the entire purpose of Monitor mode. `LoggerPort` and
  `ClockPort` are now bound in `withPorts()`.
- **A scaffolded project bound an in-memory `CachePort`**, which under PHP-FPM
  dies with the request. Measured: `throttle:5,1` never limited (12 × `200`, with
  `X-RateLimit-Remaining` stuck at 4) and `CachePort::lock()` granted every
  acquire — nothing thrown, nothing logged, and the rate-limit headers still
  correct-looking. The template now binds `FileCache`, whose `increment()` holds
  `flock(LOCK_EX)` and whose `lock()` returns a real `FileLock`, at no measurable
  throughput cost.
- **Migrations and the runtime opened different SQLite databases.** The migration
  CLI defaults to `<project>/database/app.sqlite`; both `DatabasePort` bindings
  call `fromEnvironment()`, which defaults an unnamed SQLite database to
  `:memory:`. `migrate:run` reported success and every request then failed with
  "no such table" on the schema just migrated. The template now sets `DB_NAME`
  itself, which is what makes all three consumers agree; an explicit value still
  wins.

### Changed

- **The template's queue comment was wrong in a way that loses jobs.** It claimed
  the Redis plugin's override "lets `php app/worker/run.php` drain real jobs".
  `WorkerLoop` resolves `QueuePort` from the **CoreContainer** — it must, since
  it needs a queue before it has a job to build a module container for — so a
  plugin binding `QueuePort` per request is invisible to the worker. Measured:
  HTTP pushed to Redis, the worker popped from the file queue, printed
  `Remaining in 'default': 0` and exited, and the jobs stayed in Redis with
  nothing thrown. The comment now says so and shows the core binding that fixes
  it.
- **`README.md` carries the measured performance numbers** — three SAPIs, the
  configuration lever, the framework comparison with both its caveats, the
  behaviour under load, and a real application rather than a probe.

### Documentation

- Nine pages corrected where they disagreed with the kernel, each found by
  running what the page says: `inspectBody` is a rule parameter and
  `new WafLayer(inspectBody: true)` is a fatal; `PortAwareLayerContract` takes a
  PSR-11 container, so the documented signature cannot be implemented;
  `catch (\PDOException)` in a repository never fires, because the Database
  plugin already translated it; an internally-bound listener fails loudly rather
  than silently; `FakeEventBus extends EventBus` cannot compile, as `EventBus`,
  `TransactionManager` and `DomainEventCollector` are all `final`;
  percent-decoding never widens a typed route parameter; `absolute: true`
  silently returns a relative URL with `APP_URL` unset; an undeclared env var
  does not fail the boot; and `BootException` lives in `Kernel\Boot`.
- `deployment/production.md`, `background/workers-and-jobs.md` and
  `infrastructure/cache-and-locks.md` gain what the load tests measured: pool
  sizing (4 → 32 children is 8.1× on an I/O route and −25% on a write path), the
  refusal cliff (`somaxconn` caps the accept queue whatever `listen.backlog`
  says, and PHP-FPM refuses rather than degrades), `BOOT_CACHE`'s 9.4× end to end
  against its 86× compile step, and the rule that a cache is a bet worth pricing
  — a Redis round trip measured slower than the query it replaced.

## [1.21.0] - 2026-11-11

### Added
- **`VectorStorePort` and `EmbeddingPort`** — the contracts for similarity
  search over fixed-dimension vectors, and for turning text into one. Designed by
  the same intersection rule as `DocumentStorePort`: a filter, metric or index
  type is in the port only if every store that could back it gives it one
  meaning, and anything a store cannot honour is refused at construction rather
  than approximated. No adapter ships in the kernel.
  - **Collections** have a fixed dimension (1 to 2000, the most an HNSW index can
    take) and a metric (`Cosine`, `Euclidean`, `DotProduct`) fixed per collection,
    never per query. `ensureCollection()` / `ensureIndex()` answer with a
    `VectorOutcome` in which `AlreadyExists` and `Conflict` are distinct, so a
    migration that changes a definition cannot report success while the old one
    stays in place.
  - **Search** is `VectorQuery::nearest()` with `k` (1 to 1000) and AND-ed
    filters: `Eq`, `In` and four numeric ranges. A missing field never matches,
    types are strict, a range never matches a non-number; `VectorFilter::matches()`
    executes those rules so an adapter's tests need not derive the expectation
    from the code under test. Negations, `Or`, offset and non-HNSW indexes are
    deliberately absent.
  - **`distance` is lower-is-closer for every metric** (dot product is the
    negative inner product). Ordering is `(distance, id)`.
  - **A search returns `min(k, matches)`.** The port states this as an obligation
    on the adapter, with the measurements behind it: an HNSW scan applies its
    filter after a fixed candidate list, so a filtered query can return fewer
    rows than match, or none, with no error.
  - **`EmbeddingPort`** is `embed()`, `embedMany()`, `dimensions()` and `model()`
    — deliberately nothing about prompts, tools or providers. `Vector`,
    `VectorCollection` and the other value objects live in `Ports\Vector\`.
- **Declarative route labels — `audit`, `metric`, `emits`.** A route in
  module.json / proj.json may declare observability intent and the kernel does
  the recording, so a handler carries none of it:
  `{ "method": "POST", "path": "/orders", "handler": "…@create",
  "audit": "order.create", "metric": ["orders.created"], "emits": "order.created" }`.
  - **Compiled, absent by default.** `CompileRouteManifestStage` writes a
    `labels` key onto an entry only when the route declares one, so an existing
    manifest compiles byte-identically. The derived index and the flat-manifest
    fallback carry it unchanged.
  - **A malformed label fails the boot**, naming the route: a non-string, a name
    outside `[a-z][a-z0-9._:-]*` (128 max), more than 16 per key, a label on a
    group or on the module root (it would apply to nothing), or — for a plugin
    route — an `emits` name missing from that module's `emits[]`. A project has
    no such list, so its routes are not checked against one.
  - **`RouteLabelStage`** sits at the innermost `after.execute` position (in
    front of `ExecuteStage`, behind every registered hook), so it sees the
    matched `route_entry`, the final Response and any request attribute a hook
    published. It records only when the handler RAN and returned below 400:
    a request refused earlier (404, security denial, `auth`/`throttle` filter),
    a 4xx/5xx from the handler, a thrown error and a `HEAD` probe record no
    label — "orders.created" must not tick for an order that was not created.
    Refusals are measured where they always were: `ObservabilityStage` wraps the
    pipeline and counts every request, with its matched route template and
    status, as `http.server.requests`.
  - **Sinks, and a sink that is absent is inert.** `metric` calls
    `count(string $metric, int $by = 1)` on the request's `usage` attribute
    (checked structurally; the kernel names no plugin class). `audit` calls
    `Routing\Labels\AuditLabelSink::record()` when one is bound — with a PUBLIC
    `bind()`, and the route must pull the binding's module into its graph via
    `requires[]`. `emits` dispatches `Routing\Labels\RouteEmittedEvent`
    (primitives only) through the request-scoped `EventBus`, so a listener bound
    with `bind()` in a module's `register()` resolves. No sink installed is a
    debug log line, never an error; a sink that throws is caught and logged and
    never changes the response.

- **`EventBus::ALL` — subscribe to every event.** `subscribe(EventBus::ALL,
  Listener::class)` delivers every dispatch to that listener. A consumer that
  observes rather than reacts — a webhook relay, an audit log, an event
  recorder — structurally cannot enumerate the names it wants: they belong to
  *other* plugins, and it is installed precisely because nobody knows in
  advance what the application emits. The only list available was module.json
  `emits[]`, which made every such consumer exactly as complete as a
  hand-maintained declaration.
  - **The kernel's own test harness hit this first.** `Ground`'s `EventRecorder`
    subscribed to `emits[]` one name at a time and documented that this "makes
    the recorder only as complete as that declaration". An event dispatched
    under an undeclared name was never recorded, so a test asserting it fired
    failed with *recorded: nothing* — which reads as "the dispatch never ran"
    and sends the reader to the wrong file. The recorder now subscribes to
    `ALL`, so declared-vs-dispatched drift is visible from both directions and
    not only from `plugin:check`.
  - **One literal name, deliberately not a pattern dialect.** Whether `user.*`
    should match `user.profile.updated`, and whether `.` is a separator at all,
    is the consumer's policy — and a subscriber that receives everything and
    filters is strictly more capable than one the kernel filters for.
  - **A class subscribed to both a name and `ALL` is invoked once.** The first
    consumers of this deliver *outward*, where a duplicate is a second POST to
    someone else's endpoint, charged to them — and "I subscribed to everything,
    and also to the one I care about" is an entirely natural way to arrive
    there. De-duplication is against the wildcard only: subscribing one class
    twice to one name still calls it twice, exactly as it always did.
  - **Backward compatible.** With no `ALL` subscription the dispatch path is
    unchanged, including the ordering of existing subscribers, which run before
    any wildcard listener so an observer added later cannot interpose itself
    ahead of a handler that was already there.
- **`DocumentStorePort`** — a port for schemaless document collections, with
  MongoDB and Firestore as plugin adapters. Not an alternative to
  `DatabasePort`: that one is portable because MySQL, PostgreSQL and SQLite
  answer the same language, and these two answer none at all.
  - **The query is a typed object, not an array.** `DocumentQuery` /
    `DocumentFilter` expose the ten operators that are the *intersection* of the
    two query languages, and refuse — at construction, with the reason — every
    combination only one store can run: `not-in` with `!=`, two
    `array-contains`, a range filter whose first ordering is on another field,
    more than 30 `in` values (or 10 for `not-in`), a null inside a value list.
    MongoDB would run all of them, which is exactly why they are refused here
    rather than in the adapter: otherwise the query passes every test and fails
    on whichever backend the developer was not using.
  - **Three convergences an adapter must implement**, because the two stores
    silently disagree. Ordering by a field also filters for its existence on
    Firestore; `!=` and `not-in` exclude a missing field there, and `!=` excludes
    an explicit null; and a cursor needs a total order. `requiredFields()` and
    `nonNullFields()` report the constraints to add. Measured against MongoDB
    9.0.4 over the same five documents: sorting by an optional field returns 5
    rows un-converged and 4 converged, and `{status: {$ne: 'paid'}}` returns 4
    and 2 — so a list page is quietly short, and "everything not yet paid"
    includes records that were never given a status.
  - **Indexes are the migration**, since both stores create collections
    implicitly and accept any document shape, while Firestore *errors* on a
    query with no composite index to serve it. `ensureIndex()` returns an
    `IndexResult`, and `AlreadyExists` is not `Conflict`: measured on 9.0.4,
    re-creating one key pattern under a second name fails with code 85, and
    adding `unique: true` to an existing index fails with code 86 and leaves the
    index *not* unique — the duplicate value still inserted. An adapter that
    swallows "already exists" to stay idempotent reports a green deploy with no
    constraint behind it.
  - **Capabilities are refused, never downgraded.** `DocumentStoreCapability`
    covers unique indexes, server-side validators and TTL; `ensureIndex()`
    throws when an adapter lacks one. A unique index asked for and not enforced
    removes an invariant without removing the belief in it. Firestore cannot
    honour a validator through this port at all — its own documentation states
    that "server client libraries bypass all Cloud Firestore Security Rules",
    which is how a PHP adapter authenticates.
  - **One divergence is deliberately NOT converged: `increment()` on a
    non-numeric field.** MongoDB refuses the write (measured on 9.0.4);
    Firestore overwrites it — "If the field is not an integer or double ... the
    field is set to the given value instead." Everywhere else the port narrows
    the permissive store onto the strict one, and it cannot here: detecting the
    field's type on Firestore means reading the document and writing
    conditionally, which is the read-modify-write that loses concurrent
    increments. Atomicity is the only reason the method exists, so converging
    would destroy the guarantee being converged. The port says so, and an
    adapter must report what its store did rather than paper over it.
  - **No transactions and no offset pagination, deliberately.** MongoDB's
    transactions need a replica set (a standalone 9.0.4 refuses) while
    Firestore's are always available, so a `transaction()` here would work in
    production and fail on a laptop. Firestore charges "a read for each skipped
    document", so a page number would be priced by how far a user scrolled;
    `DocumentQuery::after()` takes a cursor instead.
- **A fourth runtime surface: `RuntimeMode::Server`.** HTTP (PHP-FPM or
  OpenSwoole), CLI and worker are all request-shaped — something arrives, it is
  handled, the process ends by finishing. A server is not: it owns its own loop,
  holds state for weeks, and ends only when it is told to. `$kernel->server()`
  materializes for it, and `Kernel::mode()` now reports `server` for a process
  whose whole job is to be one.
  - **`servers[]` in `module.json`**, compiled to `server-manifest.php` by
    `CompileServerManifestStage`. A plugin declares `name`, `class`, `why`, any
    extra `requires[]` module domains, and a `restart` block
    (`{memoryMb, seconds}`). It is the in-process half of `daemon[]`: that one
    declares the EXTERNAL processes a plugin needs, this one the PHP processes,
    and both exist because a deployment missing one shows the same symptom —
    everything appears to work and nothing arrives.
  - **`ServerContract`** — `serve(ServerContext): int` and `stop(): void`.
    `stop()` is called from a signal handler, so it may set a flag or wake a
    transport and nothing else.
  - **`ServerPipeline`** supplies what every long-running loop otherwise
    re-implements, differently: the module-scoped container (plus the project's
    essentials, which now reach a server exactly as they reach a job), the
    SIGTERM/SIGINT/SIGQUIT trap with async delivery and handler restoration, the
    memory and lifetime ceilings, and the error pipeline. Failing to START is
    reported there too, not only printed — under a supervisor there may be
    nothing watching the output, and a server that never came up delivers
    exactly as much as one that crashed.
  - **`ServerContext`** hands over two containers and the distinction is the
    point: `container()` is built once for the process, for start-up
    resolution; `newScope()` is a fresh one per message or connection. Using
    the first as the second means a module that rebinds a port per scope
    (tenancy rebinding `DatabasePort`) is rebound at start-up and serves the
    wrong tenant for the life of the process — silently.
  - **`ServerLimits`** decides whether to stop; the server decides when to ask,
    because the loop is inside the server and nothing outside it gets a turn.
    Both ceilings default to OFF — one the kernel invented would surface as a
    server exiting every few hours for no declared reason, indistinguishable
    from a crash. `reason()` (`signal`/`memory`/`runtime`/`asked`) is what tells
    a clean recycle apart from a crash in a supervisor's log, which otherwise
    shows only that a process exited.
  - **`server:list`** enumerates what a deployment must run, reading the
    manifest and loading no server class, so it still works on a machine where
    no server can start. **`server:run <name>`** runs one in the foreground,
    with `--memory` and `--max-seconds` overriding the declared ceilings. Those
    are the only flags: a server's own host, port and credentials come from the
    environment, because a variable declared in `config[]` is validated at boot
    and a flag is validated by nobody.
  - A name that is not `/^[a-z0-9][a-z0-9._-]*$/`, two modules claiming one
    name, and an unknown `requires[]` domain each FAIL the boot. The class is
    checked at run time instead, because `class_exists()` autoloads and
    checking it at boot would load every server class on every HTTP request.
  - `server-manifest.php` joins the `BootStamp` sentinels, so a `BOOT_CACHE`
    written by an older kernel recompiles rather than leaving the surface
    silently inert.
  - **Verified against a real Swoole server (6.2.5), and three things differ
    when the server FORKS.** `start()` IS the loop, and in the default
    `SWOOLE_BASE` mode the process that called `run()` becomes the manager
    while workers are forks. So: `shouldStop()` has to be polled from a Swoole
    timer in ONE worker (every worker polling shuts the server down on
    whichever grew fastest); the kernel's SIGTERM trap **never fires** —
    `pcntl_signal_get_handler()` still reports it in the manager and in every
    worker, and Swoole takes the signal natively below PHP's handler table, so
    `ServerContract::stop()` is not called and flushing belongs in
    `on('shutdown')`; and the stop REASON does not cross the fork. The
    shutdown is still graceful either way — port released, no orphan.
  - **`ServerLimits` no longer claims a cause it cannot know.** It used to
    report "returned on its own", which was a false statement about a server
    that had in fact been terminated by a signal Swoole handled, or recycled by
    a ceiling detected in a worker. `ServerPipeline` now re-polls once after
    `serve()` returns, so a `seconds` ceiling IS attributed (wall clock is
    shared across a fork); a `memoryMb` ceiling and a signal are not, and the
    report says "returned after Xs with no reason recorded" plus why, rather
    than inventing one. New: `ServerLimits::hasReason()`.
  - Reference: `docs/ai-context/31_SERVERS.md`, §6 for the forking case.
- **`WafLayer`, an application firewall in the SecurityGateway.** Opt in by
  listing it first in `withSecurity([...])`. It runs before any module loads,
  so a refused request costs a few regex passes. Four default rules, cheapest
  first:
  - `malformed`: NUL or control bytes, invalid UTF-8 in the path,
    Content-Length together with Transfer-Encoding, over-long URLs, too many
    inputs.
  - `traversal`: `..` segments in the path however often they are encoded,
    climbs to system directories and `php://`-style wrappers in the query.
  - `probe`: dotfiles, WordPress, phpMyAdmin, `vendor/phpunit`, `.sql`/`.bak`
    files, `/composer.lock`.
  - `injection`: SQLi, XSS, Log4Shell and PHP-code signatures on the path,
    query, `User-Agent` and `Referer`. The body is inspected only with
    `inspectBody: true`, up to `maxScanBytes` (64 KB) per value.

  Every rule takes linear time on hostile input. A run of 8 KB of `<`, quotes,
  `../` or `/*` costs at most about 0.15 ms, and each injection signature runs
  only when the value contains a byte or word that signature requires. A clean
  GET costs about 18 µs. A value that still exhausts a PCRE limit counts as a
  match (`unscannable`), not as clean.

  Each signature is tested against the ordinary input it most resembles.
  `WafMode::Monitor` logs `waf.would_block` and lets the request through.
  `WafMode::Block` (the default) returns 403 `Request blocked.` and logs
  `waf.blocked` with the rule that fired. The 403 body does not name the rule.
  Rules can be switched off per path (`ruleExemptPaths`), IPs and CIDR ranges
  can bypass the layer (`trustedIps`), and any `WafRuleContract` can be added.
- The layer **fails open**: a rule or cache that throws is logged as
  `waf.error`, and the request goes through.
- **IP bans** are opt-in (`banAfter`, `banWindow`, `banSeconds`), need a
  `CachePort`, and never apply in Monitor mode. They are off by default
  because carrier-grade NAT puts many users behind one address. IPv6 clients
  are banned by their /64.
- A `trustedIps` entry that does not parse is ignored. It is never widened to
  `/0`.
- **`PortAwareLayerContract`.** A security layer implementing it receives the
  CoreContainer at materialize through `usePorts()`. It then resolves the same
  `CachePort` and `LoggerPort` singletons the modules get, instead of building
  a second adapter in the bootstrap.
- **`ResumableStorage`** — an OPTIONAL `StoragePort` capability for receiving
  one object as a series of chunks across several requests. `storeStream()` is
  a single request, so a phone losing signal at 90% of a 2 GB video starts
  again from zero, and a request that long has to outlive every proxy timeout
  on the path. Where chunks are assembled is the adapter's business — local
  disk appends, S3 makes multipart parts — which is exactly what a consumer
  rolling its own gets half right, since S3 refuses undersized parts only at
  the end, after every chunk has been sent. Checked with `instanceof`; a
  consumer must still work without it by accepting the whole object at once.
  Adapters must keep an upload invisible until `completeUpload()`, address
  chunks by byte offset and refuse a gap rather than zero-filling it.
- **`daemon[]` — provisioning the external process a plugin is a client for.**
  Some capabilities are a client for a separate daemon: a bus, a broker, a
  search engine. Installing one leaves a deployment a process short, and the
  symptom is always that everything appears to work and nothing arrives. A
  plugin now declares what it needs and `daemon:install` fetches, verifies and
  configures it; `daemon:status` compares installed against pinned and exits
  non-zero on drift, so it works as a deploy gate. The kernel holds the
  mechanism and knows no daemon: binary, version, checksum, config template
  and arguments all come from the plugin's own manifest.
  - The **checksum is pinned in the manifest**, committed and reviewable.
    Fetching `SHA256SUMS` from the host that served the binary verifies
    nothing, since whoever can replace one can replace the other.
  - A platform with **no pinned digest is refused** — there is no unverified
    path, because that branch becomes the one every unpinned platform takes
    silently. A mismatch deletes the download and stops; no flag skips it.
  - Exactly **one named archive member** is extracted, so zip-slip is designed
    out rather than guarded against.
  - An **existing config is never overwritten** (it holds the running
    credential); the plugin's version lands beside it as `.conf.new`. The
    generated secret is minted once, because rotating it leaves the daemon and
    the project disagreeing while both look right.
  - Nothing is started and no service unit is installed.
- **`spec:generate` — an OpenAPI document from the compiled routes.** Built
  from `route-manifest.php` rather than from annotations or a hand-kept file,
  which is what keeps it true: the manifest is what the router actually
  matches, so a route renamed, disabled by `routePolicy` or scoped to a domain
  is reflected without anyone remembering a second source. Typed path
  parameters carry their type across, and a route's `filters[]` become its
  security requirements.
- **Route filter ownership — `providesFilters` / `requiresFilters`.** A route
  naming an unregistered filter alias used to fail with the symptom ("no
  Provider registered [auth]") and leave the reader to know the cause. These
  manifest keys compile to `filter-manifest.php`, so the message can finish the
  sentence: the module solving `[http.security_filters]` declares that it
  provides this alias — is that plugin in `withModules()`? Read lazily and only
  while building the exception, and optional: an older manifest yields null and
  the message degrades to what it said before.
- **`FileScannerPort` and `FileSanitizerPort`.** Two ports, because they answer
  different questions at different costs: a sanitizer rewrites bytes in memory
  on the way in, a scanner asks a daemon with a signature database and can be
  unreachable. `FileScannerPort` is the one kernel port that must **not** fail
  open — `WafLayer` lets a request through when its cache breaks, but
  withholding a file costs a delay where serving an unscanned one distributes
  malware under the application's own domain. A verdict therefore has three
  outcomes, not two: treating an outage as clean makes a daemon restart an open
  door, treating it as infected quarantines every upload taken during one. An
  outage maps to `Pending`, withheld and retried.
- **`PubSubPort` and `NullPubSub`** — fan-out messaging, where `QueuePort` is
  point-to-point. The two look interchangeable and the failure is quiet: a
  realtime server on four workers holds a quarter of the clients in each, so an
  event published to a *queue* reaches one worker and three quarters of clients
  never see it, at random, with no error. It reproduces only under more than
  one worker — never in development. At-most-once by design, since that is what
  Redis pub/sub, NATS core and MQTT QoS 0 all do. `publish()` must not throw;
  `subscribe()` does, because it is a server's main loop.
- **`modules/pools`** — a borrow/return connection pool with `Stack` and
  `Coroutine` adapters. The second exists because under Swoole a blocking
  borrow parks the whole worker rather than the one request waiting.
- **`modules/circuit-breaker`** — open/half-open/closed over a pluggable
  `StateStore`, so the state lives wherever the deployment can share it rather
  than in a static each worker owns a separate copy of.
- **`modules/openapi`** — the document value objects `spec:generate` writes
  through. It holds no route knowledge, which is what lets the writer be tested
  without booting anything.
- **`contract.lock.json` in `modules/ground`** — a record of every string a
  plugin has published, failing on a removal or an unlocked addition. The rule
  is Appwrite's, and so is the reason: scopes are persisted by API keys, so
  they can never be removed. A key issued last year holds the literal string
  `databases.write`, and deleting that scope does not invalidate the key — it
  makes the key authorise nothing, silently, for a customer who changed
  nothing. The same shape of value is everywhere here and nothing guarded it: a
  `solves` domain sits in other plugins' `requires[]`, a route name in views and
  emails, an event name in a subscriber that will simply stop running, a config
  key in every operator's `.env`. Adds `FrameworkVars` (the variables the
  project owns, so the inspector and the lock cannot disagree about `APP_KEY`)
  and `MigratedSqlite` (a real `DatabasePort` with the plugin's migrations
  applied, so a repository is tested against SQL rather than a fake that agrees
  with it).

### Changed
- **Cheaper cached boots under PHP-FPM.** `proj.json` is decoded once per file
  version rather than once per helper call: the bootstrap asks six questions of
  it, and each used to pay a full decode. With APCu enabled the decoded file is
  shared across requests. The boot-stamp key is now xxh128 instead of sha256.
  The stamp format is unchanged, but the key changes, so the first request after
  upgrading recompiles the manifests once when `BOOT_CACHE` is on.
- **`BootStamp` gained two sentinels**, `filter-manifest.php` and
  `server-manifest.php`. Without them a cache written by the previous kernel
  would be accepted and those stages would never run, leaving both features
  silently inert — which is the exact failure the sentinel list exists to
  prevent.
- **The `modules/` packages that carry tests now run in CI.** `phpunit.xml.dist`
  gained a `Modules` suite covering `pools`, `openapi` and `circuit-breaker`.
  Until now a package whose suite was in no testsuite was a package whose tests
  could never fail, which is indistinguishable from passing. `modules/ground` is
  deliberately still outside it: its suite boots real kernels and takes ~67s, so
  listing it is a CI-time decision of its own.

### Fixed
- **A newly scaffolded project could not boot.** The project template registered
  `SecurityFilters` but not `I18n`, and `SecurityFilters` declares
  `requires: ["i18n.translation"]`. `hkm new` therefore produced a project that
  failed at `CompileServiceManifestStage` with *"Unknown module.json requires[]
  entries — no registered module solves them"* on the very first request, before
  anything had been written. `I18nProvider` is now in the template's
  `withModules()`, so a fresh project boots as scaffolded.
- **A partial `composer update` could not resolve.** The path repository for
  `modules/http` declared no version, so composer inferred `dev-main` from the
  submodule's branch while the root required `^1.0` and the lock recorded
  `dev-master` — none of which agree. The kernel's own constraint had become
  unsatisfiable against its own submodule, visible only when something tried to
  resolve. The repository now declares its version explicitly, and the other
  path packages are relocked to the state their submodules are actually in.

### Security
- **Updated Symfony to the patched releases**, clearing 6 advisories:
  `symfony/http-foundation` v8.1.9 → v8.1.11, `symfony/filesystem` v8.1.2 →
  v8.1.11, `symfony/mime` v8.1.2 → v8.1.10. The existing `^8.1` constraints
  already allowed these, so only the lock changed.
  - The relevant one for this kernel is **CVE-2026-118514**, *HEAD requests
    bypass the `methods` option*, an incomplete fix for CVE-2026-45075:
    `ROUTE_HEAD_FALLBACK` defaults to true, so a HEAD with no route of its own
    is served by the GET route. A deployment that gates on HTTP method in front
    of PHP should take this release.
  - Also covered: path escape from a base directory in `Filesystem`, path
    rules bypassed by appending to the script name, `private_ranges` trusting
    IPv4-mapped/6to4/Teredo/NAT64 clients as reverse proxies, generated URLs
    pointing at a client-chosen host, and header injection via non-token
    characters in MIME parameter names.

## [1.20.0] - 2026-10-17

### Changed
- **`hkm plugins install`/`enable`/`update` never replace a file the project
  already has.** When a plugin's copy of a published file (config, migration,
  view, layout, translation) differs from the project's, the project's file is
  kept and the plugin's version is written beside it as `<file>.updated`, to be
  merged by hand. Until now a file still exactly as it was last published was
  refreshed in place, so `hkm plugins install --latest` rewrote configuration,
  views and layouts a project had built on. `--overwrite` still replaces them
  for one run.
- The side copy is named `<file>.updated` (was `<file>.plugin-new`); a leftover
  `.plugin-new` is removed once the file matches the plugin again.
- **A plugin is refused only when the running kernel is OLDER than it needs.**
  The install gate used to require the kernel to fall inside the plugin's whole
  `kernel` range, so a project that upgraded its kernel first could not install
  a plugin declaring `~1.17` on 1.19, or `^1.13` on 2.0, although it would have
  run. Now only the range's floor refuses ("requires kernel ^1.19.0 but this
  kernel is 1.18.0, older"); a kernel above the range installs the plugin with
  a warning ("released for kernel ~1.17; this kernel is 1.19.0, newer").
  `HKM_PLUGIN_IGNORE_KERNEL=1` still overrides the floor.
- `hkm plugins install` lists every kept file and its `.updated` suggestion,
  and counts only the assets it actually wrote ("published N new plugin
  asset(s)"); it used to write the side copies silently and count every file
  the plugin owns.

## [1.19.0] - 2026-10-16

### Changed
- **A group or route with a LIST of domains keeps its route names.** Until now
  `"domain": ["brand.com", "vote.brand.com", "brand.local"]` failed the boot as
  soon as any route under it had a name, because each host's copy claimed the
  name again. A project serving one brand on several hosts therefore had to copy
  the whole group once per host, with a different name prefix on each copy.
  Every copy now carries the name. Copies of one declaration differ only in host
  (same method, same path), so the name still means one URL path, and a relative
  `route()` is correct on every host.
- The same holds for a `subdomain` list, alone or combined with a `domain`
  list, at every level that can name a host: module-wide
  (`routeDomain`/`routeSubdomain`), group, and route.
  `{"domain": ["brand.com", "brand.local"], "subdomain": ["app", "organizer"]}`
  gives six hosts and one set of names.
- An **absolute** `route()` for such a name points at the **first** host: the
  first `domain` when one is declared, otherwise the first bare label. A bare
  label names no single host, so the link falls back to `APP_URL` exactly as a
  single bare subdomain always has. Put the canonical host first.
- Two **separate** declarations claiming one name still fail the boot, even when
  their paths match. Only the copies a domain list makes of a single
  declaration share a name.
- Disabling one host's copy through `routePolicy.disable` no longer releases the
  name while the other hosts' copies still hold it. A name is released only when
  no surviving route carries it.

### Security
- `symfony/http-foundation` 8.1.9 (CVE-2026-108082, ReDoS in
  `HeaderUtils::split()`) and `symfony/expression-language` 7.4.21
  (CVE-2026-109449, unbounded nesting in the expression parser). Both were
  failing the required `composer audit` check.

## [1.18.0] - 2026-10-10

### Added
- **`hkm install --check` reports whether the web server can use the files a
  deploy does not ship, and changes nothing.** A tree pushed by git-ftp or
  rsync only ever receives what git tracks. The gitignored paths (`.env` and
  its per-domain siblings such as `.env.ekkula.ateiug`, `var/`, `userdata/`)
  are created on the server by whoever happened to create them, and their
  ownership drifts. The failure is quiet: `LoadEnvironment` skips an
  unreadable `.env.*` without a word.
- **What it checks**, for the account PHP-FPM runs as (`--as=<user>`,
  `HKM_POOL_USER`, default `www-data`):
  - that the account can reach the project through every parent directory;
  - that it can read each env file;
  - that no env file is world-readable or group-writable;
  - that every runtime directory exists;
  - that everything under `var/` and `userdata/` is writable by it.
- Access is evaluated the way the kernel evaluates it (owner class, then
  group membership, then other) from the file's real owner and group, not by
  comparing mode bits: `0640 root:root` and `0640 deploy:www-data` look
  identical in a mode table and only one of them works.
- `--owner=` adds an ownership comparison, and directories without setgid are
  reported as a warning. The command exits 1 when anything is wrong and names
  `hkm install --production` as the fix.
- **`TRUSTED_PROXIES` in the generated entry points.** `app/public/index.php`
  and `app/swoole/index.php` register the listed proxies (IPs/CIDRs,
  `PRIVATE_SUBNETS`, or under FPM `REMOTE_ADDR`) with
  `Request::setTrustedProxies()`, so `Request::ip()` and `isSecure()` reflect
  the real client behind nginx or a load balancer. Empty, the default, trusts
  nobody, so a forged `X-Forwarded-For` is still ignored.

### Changed
- **A kernel `DomainException` now answers 422, not 500.** It is the
  client-correctable business-rule failure the exception hierarchy documents as
  422, but `ErrorStage` had no rule for it, so it fell through to 500.
- **`OptimisticLockException` and `LockTimeoutException` now answer 409 and
  are classified warning.** A lost optimistic-lock race and a lock wait that
  timed out are concurrency outcomes the client can retry, not faults.
  `OptimisticLockException` extends `RepositoryException`, so it was answered
  500 and classified critical, paging someone over a race. `LockTimeoutException`
  had no rule at all, despite its own docblock describing it as warning-level.
  The 409 carries a fixed message ("The resource is busy…" / "This record was
  changed by someone else…"), not the exception's own: a lock timeout's names
  the internal lock key. The original message still reaches the log, and
  `APP_DEBUG` still shows it.
- **`ERROR_STATUS_LEGACY=true` keeps the previous mapping** for both changes
  above: the three exceptions answer 500 again and the lock exceptions are
  critical again. Status and severity are switched together, so a 500 is never
  logged as a warning. It exists for clients and alert rules that branch on the
  old codes and will be removed in 2.0.

### Fixed
- **`--help` no longer runs the command.** php-io-cli's `CLIApplication`
  handled `<command> --help`, `-h` and `help <command>` by calling `execute()`
  (the only way to give the command an IO) and printing help afterwards, so
  `migrate:fresh --help` dropped every table and `migrate:run --help` applied
  pending migrations. `printHelp()` now takes the IO directly and nothing
  executes. Requires the php-io-cli submodule bump that carries the fix.
- **`after.execute` hooks run.** They were appended behind `ExecuteStage`,
  which is terminal and never calls `$next`, so a stage registered there was
  never reached. They now sit directly in front of it, call `$next()`, and
  receive the controller's response on the way out. A hook already registered
  at `after.execute` starts running with this release.
- **Commands declared in `module.json` `commands[]` are registered.**
  `CompileCommandManifestStage` compiled them into `command-manifest.php`, but
  nothing read it, so a command declared there and not also registered in
  `Provider::boot()` did not exist. `CliPipeline` now adds every declared
  `AbstractCommand` handler whose constructor takes no parameters, not even
  optional ones, and that is not already registered by class or name;
  registration in `boot()` still wins. A command with constructor parameters
  is still left to `boot()`, because autowiring it from the core container
  could build it against the wrong `DatabasePort`. The core container fills an
  optional typed parameter from its bindings rather than leaving the default.
  The manifest is read only for `list`/`help` or a command name `boot()` did
  not register, so running an ordinary command costs what it did before.
- **`Request::ip()` works under OpenSwoole.** The generated `app/swoole/index.php`
  built its `Request` without the peer address, so `ip()` was null and
  `client.ip` was never bound.

### Security
- **`composer.lock` pins `league/flysystem` 3.36.0** (was 3.35.2), fixing
  CVE-2026-102601: the whitespace path normaliser's control-character check
  could be bypassed with malformed UTF-8 in a path, on every adapter.

## [1.17.1] - 2026-09-25

### Fixed
- **An optional constructor dependency now receives its default when nothing
  binds it.** A parameter written `?SomeContract $x = null` threw
  `EntryNotFoundException` from `ModuleContainer` whenever the module providing
  `SomeContract` was not in the request's dependency graph. bind-it falls back
  to a parameter's default only on its own `BindingResolutionException`, and
  `ModuleContainer` signals "unbound" with `EntryNotFoundException`, so the
  fallback never fired. `ModuleContainer::resolveClass()` now applies the same
  fallback to its own exception. A parameter with no default still fails
  loudly, unchanged.

## [1.17.0] - 2026-09-17

### Added
- **`Plugins` and `plugin_installed()`** — is a module actually installed in
  this application? Answered from the compiled `service-manifest.php`, whose
  keys are the `solves` domains of everything the project passed to
  `withModules([...])`, so it needs no knowledge of any particular plugin and no
  directory scan. `plugin_installed('tenancy.routing')` takes a domain or a
  module.json `name`, and several at once; `installed_plugins()` returns the
  whole map; `Plugins::ensure(...)` throws a `KernelException` naming what is
  missing AND what IS registered, because the usual cause is a domain spelled
  differently from the plugin's `solves` rather than a plugin that is really
  absent.

  A module that cannot work without another one should still declare it in its
  own `module.json` `requires[]` — `CompileServiceManifestStage` fails the BOOT
  there, which an operator sees at deploy time instead of when a request happens
  to reach the feature. This is for what `requires[]` cannot cover: an OPTIONAL
  integration that should light up when a plugin is present and degrade quietly
  when it is not, and code running outside the module graph — a standalone CLI
  entry point, a bootstrap file, a template — which has no `module.json` to
  declare anything in. An absent plugin is therefore a `false`, never a throw,
  unless `ensure()` is the call.

## [1.16.0] - 2026-09-15

### Added
- **`RangeReadableStorage`** — an optional interface a `StoragePort` implements
  to report an object's `size()` and open part of it with `readRange()`.
  `readStream()` was the only read the port declared, and on S3 it returns a
  network body that can be neither stat'ed nor seeked, so a consumer honouring
  `Range` (a PDF reader paging a large document) served ranges on the local
  driver and silently sent whole objects on S3. Checked with `instanceof`, like
  `DriverAware`, so existing `StoragePort` fakes need no change; a consumer
  falls back to `readStream()` when the bound port does not implement it.

## [1.15.0] - 2026-09-14

### Added
- **Scheduled tasks, declared in `module.json`.** A module lists `schedule[]`
  entries — a `name`, a cron expression or alias such as `@hourly` in `at`, and
  EITHER a `job` or a `command`, with optional `queue`, `timezone` and
  `withoutOverlapping`. `CompileScheduleManifestStage` parses every expression
  at boot, so an impossible schedule (`"0 25 * * *"`) fails the boot naming the
  field instead of silently never running; naming both a job and a command, or
  neither, fails it too. One crontab line drives the application:
  `hkm cli schedule:run` every minute dispatches whatever is due — a `job` is
  pushed onto the queue, so it gets the worker's retries and timeout, and a
  `command` runs through the CLI pipeline exactly as if typed. `schedule:list`
  shows what is declared. `withoutOverlapping` takes a `CachePort` lock keyed by
  task name, which is what makes the scheduler safe on several servers at once;
  with no cache bound, a guarded task is skipped and logged rather than run
  unguarded.
- **`MetricsPort` and `TracerPort`, and an `ObservabilityStage` on every
  request.** The kernel already propagated a correlation id; it had no seam for
  the aggregate numbers or for where a request's time went. Both ports are
  StatsD/OpenTelemetry-shaped and dependency-free. The stage sits inside
  `CorrelationIdStage` and outside security and routing, so a denied request and
  an unmatched one (labelled `unmatched`) are still measured, and it labels by
  route TEMPLATE, never by path, so a metric cannot mint one series per id. With
  neither port bound, shared no-op implementations cost one `hrtime()` pair per
  request. An adapter must not throw.
- **`DriverAware`** — an optional interface a `DatabasePort` implements to name
  the SQL dialect behind it. Checked with `instanceof`, like `RequestAware`, so
  the many in-memory test fakes of the port need no change; a consumer falls
  back to configuration when the bound port does not implement it.
- **`hkm ppkg` — the native package manager.** The Composer-compatible package
  manager from `modules/hkm-ppkg`, now a submodule, runs under the launcher:
  `install`, `update`, `require`, `remove`, `autoload`, `audit`, `outdated` and
  the rest, writing the same `composer.lock` and `vendor/` Composer does.
  Composer PLUGINS are not run; `hkm ppkg compat` names each one a project uses
  and what it would have done. `hkm ppkg test-env <dir>` builds a plugin's test
  `vendor/` from the kernel's own and the checkouts already on disk.
- **A feature test bench.** `tests/Feature` boots a real kernel and pushes real
  Requests through the real `HttpPipeline` — manifests, matcher, dependency
  graph, scoped containers and stages all real, only the database, cache and
  queue faked — and runs as its own `Feature` suite. It exists for the class of
  defect a unit test cannot see: a controller signature a stage no longer
  matches, or a route that resolves to nothing.

### Changed
- **The route compiler is split into `Kernel\Boot\Routing`.**
  `CompileRouteManifestStage` was 1,200 lines doing six jobs and could only be
  tested by compiling a whole manifest. The jobs now live in `RouteNormalizer`,
  `DomainComposer`, `GroupExpander`, `RouteCompiler` and `RoutePolicy`, each
  tested on its own, and the stage keeps only their order. The public shape of
  `route-manifest.php` is unchanged; each dynamic route in `route-index.php` now
  also carries its route key, which is what lets a metric be labelled by
  template. An index compiled by an older kernel still serves.
- **A fetched plugin is verified without Composer when that is possible.**
  `hkm plugins install` used to run `composer install` inside every plugin to
  reach phpunit — a dependency resolution across a few dozen `vcs` repositories,
  throttled by GitHub's anonymous rate limit. It now first builds the test
  environment from the kernel's own `vendor/` plus the sibling checkouts on
  disk, and falls back to Composer whenever that cannot be trusted: no phpunit,
  or a test dependency with no checkout. `HKM_PLUGIN_TESTS_COMPOSER=1` forces the
  Composer route.
- **`RichGraph` articles take `inLanguage`** — the language of the CONTENT,
  which can differ from the page's — and an article with no `authorName` names
  the publishing Organization as its author, as Google recommends for content
  that is contributed rather than bylined.

### Fixed
- **Error responses had no correlation id.** `ErrorStage` wrapped
  `CorrelationIdStage`, so the request it caught an exception on was the one from
  before the id was attached: every error envelope's `requestId` was empty,
  every notifier received an empty correlation id, and error responses carried
  no `X-Correlation-ID` header — the id was on every response except the ones
  anyone would need it for. The two stages now run the other way round.
- **`hkm plugins update` overwrote files a project had edited.** It replaced
  every published file whose bytes differed from the plugin's copy, with no way
  to tell a project's customisation from a stale copy — a customised layout, view
  override or translation was lost on the next update — and when two plugins
  published the same path, each update overwrote the other's. The installer now
  records a SHA-256 of every file it publishes in `var/plugin-assets.json`. A
  file still exactly as published is refreshed; one that was edited, never
  recorded, or written by another plugin is KEPT, and the plugin's version is
  written beside it as `<file>.plugin-new`, listed with the other plugin named.
  `--overwrite` restores the old behaviour for one run, and `enable` never
  overwrites. A manifest written before this release has no hashes, so its first
  update keeps every file that differs rather than guessing.
- **Every page head carried two `<title>` elements and two descriptions** when
  `SeoHead` embedded a SiteSEO Open Graph document, which renders its own. Only
  that document's `og:` and `twitter:` tags are kept.
- **Ctrl+C left the Vite dev server running.** The frontend template's hot-file
  cleanup installed `SIGINT`/`SIGHUP` listeners, and Node removes its default
  terminate the moment one exists — so the shell got its prompt back while the
  orphaned server kept the port, and its readline failed with `Error: read EIO`
  on top of the next command typed. The handler now cleans up, restores the
  default and re-raises, and registers once per process across dev-server
  restarts.

### Security
- **`composer/composer` 2.10.2 → 2.10.3** in the kernel's development
  dependencies, for CVE-2026-84361 — arbitrary command execution through a
  malicious package's Perforce source URL. It was never in a release bundle,
  which installs without development dependencies, but `composer audit` failed
  every build until it moved.

### Removed
- `templates/app/apache.conf.example` and `templates/app/nginx.conf.example`,
  and `hkm new` no longer writes them into a new project. The nginx or Apache
  configuration a deployment runs is generated by the Edge plugin
  (`hkm edge:apply`).

## [1.14.0] - 2026-09-05

### Added
- **`hkm service` — run a project's queue worker as a supervised service.**
  `hkm worker --queue=mails` is a foreground process: it dies with the terminal,
  it does not come back after a crash or a reboot, and nothing collects its
  output. Every deployment therefore hand-wrote the same unit file. The command
  generates it for whichever supervisor the host runs — systemd or launchd, with
  `--platform` to override so a Mac can produce the Linux unit it will deploy —
  in four verbs: preview (the default, which writes nothing), `write`,
  `install [--start]` and `remove`. Scope is `--system` or `--user`, defaulting
  to system on Linux and to a user agent on macOS, where a LaunchDaemon running
  as root is the wrong answer on a developer machine. `--dry-run` (`-n`) reports
  every write and every command for the three mutating verbs and performs none
  of them.

  Three things the generated unit gets right that a hand-written one usually
  does not:

  - **`ExecStart` runs the LAUNCHER** — `hkm worker -p <root>`, not `php` plus an
    absolute `vendor/autoload.php`. The launcher self-locates the kernel, so a
    kernel upgrade that moves a version-stamped install directory cannot
    silently break the queue. `--exec=php` emits the direct form for a server
    with no launcher installed, and states the pinned autoload's cost in the
    unit itself.
  - **`TimeoutStopSec` / `ExitTimeOut` is 90s.** The worker traps SIGTERM and
    finishes the job in flight before exiting — that is what makes a redeploy
    safe — and launchd's 20s default SIGKILLs it mid-transaction instead.
  - **`PATH` and `HKM_PHP_BIN` are pinned.** A service inherits none of a login
    shell's PATH, and `/opt/homebrew/bin` is on neither manager's default. The
    entire diagnostic without the pin is `error: FileNotFound`, with nothing
    anywhere naming php. Found by running the generated unit, not by reading it.

  Values reaching the unit are validated rather than interpolated: a queue name
  may hold only `[A-Za-z0-9._:-]`, so nothing can append an argument or a
  directive; `ExecStart` tokens containing whitespace are quoted; plist strings
  are XML-escaped.

### Fixed
- **The worker entry point ignored every command-line flag.** `hkm worker` and
  `hkm run --worker` forward their arguments verbatim to `app/worker/run.php`,
  which read only `WORKER_QUEUE` from the environment — so
  `hkm worker --queue=mails` was accepted in silence and drained `default`
  instead. That is the failure mode with no signal at all: no error, no warning,
  a running worker, and the wrong queue. The entry point (and the scaffolding
  template new projects get) now parses `-q/--queue`, `-n/--max-iterations`,
  `--memory` and `-h/--help`, each overriding the matching environment variable,
  and **rejects an argument it does not recognise** rather than ignoring it. The
  environment fallbacks moved from `getenv()` to `env()` at the same time: the
  loader injects `.env` into `$_ENV` and deliberately skips `putenv()`, so
  `getenv('WORKER_QUEUE')` could not see a value set in the project's `.env`.

## [1.13.1] - 2026-09-04

### Changed
- **`EventBus::dispatch()` now returns the listener failures it isolated**
  (`array<class-string, \Throwable>`, empty on full success). Isolation was
  right — one broken subscriber must not stop the others — but callers had no
  way to tell it apart from success, and one of them was a transactional
  outbox. A mis-scoped listener threw, the bus swallowed it exactly as designed,
  the outbox marked the row dispatched because `dispatch()` had returned
  normally, and the row was consumed and never retried: a tenant membership was
  lost permanently while the table recorded `status=1, attempts=1,
  last_error=NULL`. Adding the value is backward compatible — every existing
  `$bus->dispatch($e);` ignores it and behaves exactly as before — but anything
  that RECORDS delivery should now check it and re-queue rather than consume.

### Fixed
- **A listener that could not be resolved was reported as a broken constructor.**
  `resolveListener()` caught every container failure and fell back to
  `new $listenerClass()`. For a listener with constructor arguments that threw
  `ArgumentCountError`, so a `bindInternal()` binding — which the container had
  already refused with a `ScopeViolationException` naming the scope, the class
  and the fix — was logged as "Too few arguments to function
  …::__construct()". Every reader then went to the listener's constructor,
  which was correct, instead of to the binding, which was not; the same shape
  had already been misdiagnosed twice before. `new` is now attempted only when
  it can actually succeed (a constructor with no required parameters);
  otherwise the container's own exception is rethrown untouched.

## [1.13.0] - 2026-09-03

### Fixed
- **`hkm install --owner=` left every plugin file owned by the deploying user.**
  A project's plugins are not in the project: `hkm plugins install` keeps one
  copy per (plugin, version, origin) in the global store and links the project
  at it, so `plugins/Logger` is a symlink out of the tree. Both halves of the
  hardening pass stopped at that boundary by design — `hardenTree` skips
  symlinks because a chmod would follow one and rewrite a target outside the
  project, and the chown only walked the project root. The result was a project
  that verified clean and could not serve: every file the pool has to read
  first, every Provider and every controller a route resolves to, still belonged
  to whoever ran the command, under a report that said `Project owned by
  deploy:www-data`. `--owner` now also chowns the store versions the project
  links to, plus the directories between them and the store root so the trees it
  just chowned can be reached. Only the versions THIS project links to: the store
  is shared by every project on the machine, and claiming all of it for one
  project's web account is not that command's call.
- **`--production` reported a reachable project while the plugins were
  unreachable.** The traversal check walked the parents of the project root only.
  Since the store moved out of the project it defaults to `$HOME/.cache`, which a
  deploy under sudo resolves to `/root/.cache` — 0700 on every mainstream distro
  — so the chown succeeded on every entry and the site still could not read one
  of them. The check now covers the store's own parents, with its own remedy:
  relocate the store (`hkm plugins store --set=`, or `HKM_PLUGIN_STORE`) rather
  than widen a home directory to reach a cache.
- **A plugin that gained an env var never got it.** `hkm plugins enable` returns
  early when the plugin and its dependencies are already wired, so a plugin
  declaring a new `config[]` entry in a later version left an `.env` block that
  was now incomplete — and the boot failed on the missing key with nothing
  pointing at the cause. Enabling an already-enabled plugin now tops up its
  block. Safe by construction: the seeder only ever ADDS keys the file does not
  already mention, in any form, so a real secret is never rewritten.
- **`.env.example` documented the Tenancy control-plane switch as a hostname.**
  `TENANCY_CONTROL_PLANE=admin.example.com` reads as "the control plane lives
  here"; the plugin declares the key as `type: bool`, where any non-empty string
  is truthy — so the example value silently turned tenant routing OFF for anyone
  who uncommented it. Corrected to a bool, with `TENANCY_CENTRAL_DOMAINS` (a
  real declared key that was missing) added beside it and the mode values named.
  The plugin's own `module.json` stays the authority; this is the example
  catching up to it.
- **Re-seeding wrote a second block for the same plugin.** The append was
  unconditional, so a plugin seeded twice got two `# ─── Auth ───` headings, and
  three after that. Every key was still present exactly once, so nothing broke —
  the grouping the block exists to provide just quietly stopped being true. New
  keys are now merged into the block the plugin already owns, keeping the blank
  line that separates it from the next one.

### Added
- **`hkm env` — audit and tidy a project's `.env`.** A dotenv file accumulates:
  a plugin seeds its block on enable, someone appends a key at the bottom to try
  something, a second plugin declares a variable the first one already did. None
  of that is an error anywhere. The loader resolves a repeated key silently, the
  boot succeeds, and the value in effect is whichever line happens to be last —
  a file that works and does not say what it is doing.
  - `hkm env` reports duplicates with every occurrence's line number and marks
    which one is live. That marker is the point: `LoadEnvironment::setVar`
    overwrites on each call and the cascade reads a file top to bottom, so the
    LAST active assignment wins — the opposite of what most people assume when
    they append a key to the bottom of a .env.
  - `hkm env dedupe` asks per key rather than choosing. The right survivor is
    not derivable: `DB_HOST=localhost` on line 12 and `DB_HOST=10.0.0.4` on line
    88 are both plausible, and the one in effect is as likely to be the accident
    as the intent. `--keep=effective` is the scriptable form that cannot change
    behaviour; `--keep=first` / `--keep=last` are positional.
  - `hkm env group` reorders the file into blocks: a key a plugin declares in its
    `module.json` `config[]` goes under that plugin, otherwise under the feature
    its prefix names, otherwise `Ungrouped`. Comments attached to a key move with
    it, comments attached to nothing are rescued into a `Notes` block rather than
    dropped, and the pass refuses to write unless every key AND every
    informational comment that went in comes out again.
  - Every write leaves the previous file beside it as `.env.bak`, at 0600.
- **A project is found from anywhere inside it.** `resolveRoot` checked the exact
  working directory, so `hkm env` in `<project>/app` answered "'.' is neither a
  project folder (with proj.json) nor a registered name" about a project one
  directory up. It now walks up to the filesystem root, the way git, composer and
  npm all find theirs — for every command that takes a `[path|name]`, not just
  `env`. An EXPLICIT path stays exact: the same resolver backs
  `hkm install --owner`, and a command that chowns a tree must never quietly
  retarget itself above where it was pointed.

## [1.12.1] - 2026-09-02

### Fixed
- **A plugin fetch asked for a GitHub account, for a repo that is public.**
  `FileManager` was the one hyphenated plugin missing from the slug override
  table, so it resolved to `hkm-plugin-filemanager` — a repository that does not
  exist. GitHub answers **404 for "does not exist" and "not yours" alike**; it
  will not confirm a private repo to an anonymous request. Git cannot tell those
  apart, assumed the second, and stopped to ask for a username and password that
  no account could have satisfied. Added the override, plus tests pinning every
  multi-word folder to its real hyphenated slug (and round-tripping back to the
  PSR-4 folder name) so the next repo added with a hyphen cannot drift the same
  way.
- **Git could block a deploy on a credential prompt.** The plugin fetch inherited
  the terminal, so an unreachable remote hung `hkm install` on a password box
  until somebody killed it — on a deploy box or in CI, indefinitely. Every git
  invocation now runs with `GIT_TERMINAL_PROMPT=0` and SSH `BatchMode=yes`: a bad
  remote fails immediately and the call site names the plugin and URL, which is
  the information actually needed. `HKM_GIT_INTERACTIVE=1` restores the prompt
  for a genuinely private remote you intend to authenticate against by hand.

## [1.12.0] - 2026-09-02

### Fixed
- **A project installed with `--production --owner=` still could not be served
  by PHP-FPM.** The pass only ever touched `var/` and `userdata/`, so every
  directory a request actually reads — `app/public_html`, `src/`, `vendor/`,
  `plugins/` — kept the deploying user's ownership and whatever mode the clone
  arrived with. The pool could write logs it was never going to reach the code
  to produce. Three separate reasons a boot failed, each fixed:
  - the pass now covers the WHOLE project tree, and runs LAST — after
    `composer install` and the plugin fetch, both of which create `vendor/` and
    `plugins/` as whoever ran the command. Running at step 3, as it did, meant
    the two largest directories in the project were created *after* the
    permissions were "fixed".
  - `.env` was chmod'd `0600`. PHP-FPM running as another account cannot read
    `APP_KEY` through that, and the boot fails on a file whose mode bits look
    deliberate. It is now `0640` — group-readable, never group-writable, never
    world-anything.
  - nothing reported that the pool could not TRAVERSE to the project. Reaching
    `app/public_html/index.php` needs execute on every parent directory, and a
    home directory is `0700` on a stock Debian install — unfixable from inside
    the project, so the offending parents are now named (reported only, never
    changed).

- **The installed kernel was left at whatever the installing account's umask
  produced** (`tools/install.sh`). `/opt/hkm-kernel` is shared infrastructure —
  every PHP-FPM pool on the box loads its PHP out of that one tree, and none of
  those pools runs as the account that installed it. With `umask 027` or `077`
  the whole tree landed 0750/0700 and every site died with "Permission denied"
  on a kernel file, while the install reported success because the installer
  could obviously read what it had just written. The installer now normalises
  the tree it lays down: directories traversable, files readable, and anything
  that WAS executable still executable.

### Changed
- `hkm install --production` / `--owner=` now apply a split-ownership model:
  code owned by the deploy user and only READABLE through the web server's
  group (`2750`/`0640`), `var/` and `userdata/` group-writable (`2770`/`0660`).
  EVERY directory carries setgid, code included: the group is the only thing
  granting the pool access, so a file created later — a log written at 3am, a
  file a `git pull` lands — would otherwise take the creating account's primary
  group and drop out of the share, and each deploy would silently un-share
  whatever it touched.
  Code is never group-writable in either profile — an FPM pool that can rewrite
  the PHP it executes turns any file-write bug into code execution. An
  already-executable file keeps its exec bit (re-granted only where the profile
  grants read, so `bin/psp` and `vendor/bin/*` survive at `0750`, not `0751`),
  and `.git` is skipped by both the chown and the chmod.
- The pass re-stats what it changed and reports any mode the filesystem
  refused, instead of reporting success for a chmod the kernel rejected.


## [1.11.0] - 2026-09-02

### Fixed
- **The migration engine only worked on MySQL** (`modules/let-migrate`). A
  commit titled *"refactor: remove deprecated methods"* had restored `src/`,
  `tests/` and the README byte-for-byte to their state before a day of merged
  PR work — undoing four driver fixes and a Laravel-parity alias, and deleting
  the eight tests that covered them. Nothing was failing that the deletion
  fixed. Restored and carried forward:
  - `ALTER TABLE` compiled MySQL syntax for every driver — additions batched
    into one comma-separated statement, indexes added with `ADD KEY`, and drops
    running columns BEFORE the indexes over them. A rollback written in the
    correct order was reordered by the compiler into one that could not run
    anywhere but MySQL, in the one direction nobody exercises until they
    uninstall a plugin.
  - PostgreSQL rejected `BOOLEAN DEFAULT 1`, and `modifyColumn()` emitted three
    `;`-joined statements into a clause the extended query protocol refuses.
  - SQLite could not add a foreign key to an existing table, and `modifyColumn()`
    compiled `CREATE TABLE "__tmp_users" ()` — it was broken outright, because
    the rebuild SQLite requires was driven from a blueprint holding only the
    delta. It now reconstructs the full table from the `SchemaInspector`,
    carrying existing indexes across and unwrapping defaults so a literal is
    not re-quoted on every rebuild.
  - Seeding a second database in one run died with *Cannot redeclare class* —
    reachable the moment one run seeds once per driver, which is what
    `hkm ground migrate` does.
- **PostgreSQL: every schema lookup silently matched nothing.** The driver and
  inspector used libpq's `$1` placeholders, which PDO neither understands nor
  rejects — so `tableExists()` answered `false` for a table with seven columns,
  and the inspector reported no columns, indexes or foreign keys. Anything
  guarded by `hasTable()`, and everything built on schema diffing or dumping,
  was quietly wrong on that driver. Found only by executing against a live
  server.
- **SQL Server emitted invalid T-SQL for every column addition and every
  foreign key** — `ALTER TABLE … ADD COLUMN` (T-SQL has no `COLUMN` keyword
  there) and `ON DELETE RESTRICT` (unimplemented; its actions are `NO ACTION`,
  `CASCADE`, `SET NULL`, `SET DEFAULT`). Both are argued from the T-SQL
  specification and are **not** verified against a live server — none was
  reachable — but each replaces SQL the server rejects outright.
- **`MigrationConfig`: singular `path` overrode plural `paths`** instead of
  acting as its fallback, so a config carrying both silently ran one directory
  and ignored the array — failing by doing less work rather than by erroring.
- **`Blueprint::dropColumn()` accepted one column**, so `dropColumn('a', 'b')`
  silently dropped only `a`. Now variadic, and the `drop*` methods chain.

### Added
- **`useCurrent()` / `useCurrentOnUpdate()` / `bigIncrements()`** — Laravel
  parity, so a ported migration compiles unchanged. Without them the failure is
  a fatal *Call to undefined method* raised the moment the migration runs,
  during a deploy.
- **`StatusRenderer`** — `migrate:status` as normalised data, aligned table
  lines and JSON from one source, so the human and `--json` views cannot
  disagree.
- **`tests/Live` — the migration compiler executed against every reachable
  engine.** Configured with `LETMIGRATE_DB_MYSQL` / `_PGSQL` / `_SQLSRV`
  (`GROUND_DB_*` honoured); each run uses its own scratch database and drops it.
  A driver that is unconfigured or not answering SKIPS with the reason, never
  counted as a pass. This release was verified on SQLite, MariaDB 12.3 and
  PostgreSQL 18; SQL Server skipped, and says so.

### Changed
- `docs/guides/18_MIGRATIONS.md` — `->useCurrent()` and `->useCurrentOnUpdate()`
  now exist, so the anti-pattern entry saying they do not is corrected. The
  `->index()` half stands: an index is declared on the Blueprint, not the
  column.


## [1.10.1] - 2026-09-01

### Fixed
- **`hkm ground init` generated a CI workflow that called a binary nothing
  installs.** The generated `.github/workflows/ground.yml` ran
  `vendor/bin/hkm-ground check --here` and `vendor/bin/hkm-ground migrate
  --strict`, but this package declares `"bin": ["bin/hkm-cli",
  "modules/ground/bin/ground"]` — so what a plugin actually gets in its
  `vendor/bin` is `ground`. No package has ever shipped a `hkm-ground`
  executable, and `alfacode-team/ground` is not published separately at all: it
  is a path repo inside this repository, reachable only because the kernel
  autoloads it.

  So every plugin that ran `ground init` got a workflow whose first step could
  only ever exit 127, `No such file or directory` — and it failed at the step
  AFTER `composer install` succeeded, which reads like the plugin is broken
  rather than like the workflow named the wrong file. Five plugin repositories
  had already been scaffolded with it.

  The generator now emits `vendor/bin/ground`. Existing checkouts need the two
  lines changed by hand or `ground init` re-run; nothing else in the workflow
  moves.

## [1.10.0] - 2026-09-01

### Added
- **`ground dev` renders a plugin's pages on a BENCH rather than bare.** The
  generated entry handed Pageflow's `<App>` no `children`, so a page that
  declares no `.layout` — three of the eight plugin admin pages on disk — opened
  as unstyled markup on a white document, which reads like the page is broken
  rather than like a one-line assignment has not been written yet.

  The entry now frames every page in `GroundFrame` (`@ground/dev`, new, in this
  package's own `ui/`). It is a FRAME, not a replacement layout: the production
  tree renders untouched inside it, because `ground serve` running the real
  pipeline is the only reason to trust what it shows. The layout therefore
  becomes a control rather than a decision — `page` (the page's own `.layout`,
  else the admin shell for an `admin/Pages` page and nothing for a `site/Pages`
  one), `bare`, `admin`, `auth`.

  The bench also carries what only ground knows: every page from the glob with
  the route that renders it (a page no route reaches was previously unreachable
  in a browser at all), the plugin's routes with prefixes and filters resolved,
  the Pageflow page object, and an `adminShell` seeder.

- **`PluginManifest::expandedRoutes()`** — every route with its module and group
  prefixes, names, filters and `requires` resolved. `allRoutes()` deliberately
  leaves entries as written, which is right for checking declarations and wrong
  for anything that navigates: a route declared `/{id}` inside `{"prefix":
  "/admin"}` under `"routePrefix": "/api"` is served at `/api/admin/{id}`.

- **The `--sidebar-*` design tokens**, in the shared frontend theme. The admin
  shell in `@pageflow/admin` names eleven of them (`bg-sidebar-bg`,
  `text-sidebar-fg-muted`, `w-[var(--sidebar-width)]`, …) and not one was defined
  anywhere — the shell was ported out of HKM 0.3 and its stylesheet was left
  behind, so the sidebar rendered transparent with no width in every project. An
  undefined custom property is not an error, so nothing reported it.

### Fixed
- **`ground dev` marked only ONE surface hot, so pages on any other surface got
  no scripts at all.** PHP looks for `{surface}-hot` for whichever surface the
  CONTROLLER named; `--mode` wrote one file. A plugin whose pages render on
  `site` therefore served a bare shell with an empty `#app` while `yarn dev` sat
  there reporting itself ready on `admin` — no error in the PHP log, nothing in
  the console. One server serves every entry under the same root, so every
  declared surface is now marked hot.

- **A dev server that failed to start deleted a running one's hot file.** The
  cleanup was armed in `configureServer`, which runs before the port is bound,
  so with `strictPort` a second `yarn dev` exited during startup and removed the
  hot file belonging to the server that was working. Ownership is now claimed
  inside the `listening` handler, and the teardown hooks are armed there too.

- **`ground dev` loaded no CSS at all.** The generated config had no Tailwind
  plugin and the entry imported no stylesheet, while the pages, the shared `@ui`
  kit and the admin shell are all Tailwind-only. Every page rendered unstyled.
  The workspace now generates a stylesheet — the kernel theme inlined, so
  `@import "tailwindcss"` resolves from a location that has it — with explicit
  `@source` directives, since Tailwind's automatic scan stops at gitignored
  directories and every file that matters is outside it.

- **The scaffolded vitest tests never applied a page's `.layout`.** They rendered
  a bare `<Page />`, so the shell around it — the thing most likely to break —
  was never exercised. They now apply `Page.layout ?? AdminLayout`, which
  immediately surfaced that jsdom implements neither `matchMedia` nor
  `ResizeObserver`, both reached by `AdminLayout` on its first render; the
  generated `setup.ts` now supplies both. `@testing-library/dom` was also missing
  from the generated `package.json` — a peer of `@testing-library/react` since
  v16, without which the whole suite dies on import.

- **The shared `ThemeProvider` did not implement the API its own consumers
  call.** It exposed `{ theme, toggle }` with `theme: "light" | "dark"`, while
  `@pageflow/admin`'s `ThemeToggle` destructures `setTheme` and calls it with
  `"light" | "dark" | "system"` — so every click on the theme switch called
  `undefined` — and the shared `sonner.tsx` does `const { theme = 'system' }`.
  Neither failure is visible to a type-check or a build. The provider now
  exposes `setTheme` and `resolvedTheme`, treats `system` as a real third state
  that keeps tracking the OS, and guards `localStorage` in both directions (the
  unguarded read in the state initializer took the whole app down before first
  paint in a private window).

### Changed
- The default theme is now `system` rather than `light`. Anyone who has never
  chosen one follows their OS — which is what `sonner.tsx` already assumed.

## [1.9.0] - 2026-08-31

### Added
- **`ground migrate` runs the whole dependency CHAIN, seeds it, and separates
  the CENTRAL and TENANT databases.** Three related gaps, all of which let a
  green tick stand for a schema that could not deploy:

  - *The chain.* Only the target plugin's migrations ran. A plugin's schema does
    not stop at its own tables — tenancy's `user_tenants` has a foreign key onto
    `users`, which the User plugin owns — so running one plugin alone rehearsed
    something no project ever does. The chain is the same transitive `requires[]`
    walk that decides what a REQUEST loads, so it cannot disagree with what
    `ground serve` boots. `--with` names an undeclared dependency, `--alone`
    restores the old behaviour.
  - *Seeding.* Seeders now run against the freshly built schema, before the
    rollback. A seeder is the first thing to notice a column a migration renamed,
    and it exercises the schema the way the application will — real INSERTs, real
    constraints, real defaults.
  - *Central vs tenant.* `database/migrations` builds the central database and
    `database/tenant-template` builds ONE tenant's. Running both into a single
    scratch database made ground the only place those tables coexist: a
    tenant-template migration declaring `foreign('user_id')->on('users')` applied
    happily, while in production `users` lives in a different database where no
    engine can point a key. Each layer now gets its own database, created and
    dropped independently, with its own seeders (`database/seeders`,
    `database/tenant-seeders`).

  Because SQLite records a foreign key to a missing table without complaint —
  and `PRAGMA foreign_key_check` returns nothing on empty tables — the harness
  reads the declared keys and fails a layer whose parent table it did not build.
  That caught `social_identities.user_id → users` in a tenant schema.

- **Ground reads the plugin's own `.env`, and `ground init` writes it.**
  Ground already synthesised an environment — `APP_KEY`, `APP_ENV=testing`, and
  each `config[]` var's default or a type-correct placeholder — which is what
  lets a plugin boot with no configuration at all. What it could not know was a
  REAL value: a sandbox API key, a local MailHog host, `APP_DEBUG=false` for an
  afternoon. Those are properties of one machine.

  `init` now writes a `.env` seeded from the `config[]` declarations of the
  plugin AND every plugin it depends on, grouped by which one declared each var,
  and merges on re-run so a key someone pasted in survives. Precedence is
  `config[] default/placeholder` → `.env` → `PluginGround::env()`: a test naming
  a value still wins, because that value is a precondition of the test and must
  not depend on a file the test never mentions.

  Vars WITHOUT a default are written commented out — deliberately unlike
  `hkm plugins enable`, which writes them as an active empty `KEY=` so a project
  boot fails until the secret is supplied. That is right for a project and
  exactly wrong here: an empty string is a value, it would override ground's
  placeholder, and the bench would stop booting. The `.env` is gitignored.

- **Seeding a second database in one run died with "Cannot redeclare class".**
  LetMigrate's `SeederRunner` `require`d every seeder file unconditionally, and
  `require` EXECUTES it — so a seeder declaring a named class could be loaded
  only once per process. Nothing hit that until `ground migrate` began seeding
  once per driver in a single run; with SQLite alone there was one target and
  one load. It now skips the require when the class is already in memory and
  instantiates it directly, while `return new class {...}` files — which declare
  no named class — are still required every time, as they must be.

- **`ground init --ignore` — refresh a plugin's .gitignore and nothing else.**
  The ignore list grows as ground learns to generate more (a dev workspace, a
  lockfile from a different package manager), and an existing plugin then needs
  only that one step. Running the whole of `init` to get it would also scaffold
  a CI workflow and reinstall dependencies the plugin never asked for.

  The list itself now covers everything ground or its toolchain writes:
  `/vendor/`, `/node_modules/`, `/ui/node_modules/`, the generated
  `ui/package.json` and all three lockfiles, `ui/vitest.config.ts`,
  `ui/tsconfig.plugins.json`, `ui/.ground/`, `ui/dist/`, `ui/.vite/`,
  `composer.local.*`, `ground.databases.json`, `docker-compose.ground.yml` and
  the phpunit caches. Tests, fixtures, `phpunit.xml` and migrations stay source
  and are deliberately NOT ignored.

- **`ground drop` — remove scratch databases a killed run left behind.**
  `migrate` drops its own in a `finally`, so normally there is nothing to do;
  `GROUND_KEEP_DATABASE=1`, a hard kill, or a crash inside the drop itself each
  leave a whole database sitting on a server under an unrecognisable name. It
  only ever touches the `ground_` prefix, refuses anything else by name, and
  `--list` shows what it would do.

- **`hkm ground dev` — `yarn dev` inside a plugin, with HMR, against the real
  kernel.** A plugin's pages import `@pageflow/react`, `@ui/button`,
  `@providers/theme` — aliases that only existed after `hkm ui sync` had
  mirrored the plugin into a PROJECT. So "let me see this page in a browser"
  answered "first build a project", which is the wrong answer while the plugin
  is the thing being written.

  The command generates a gitignored Vite workspace at `ui/.ground/` (config,
  one entry per surface declared in `ui.json`, a `dev` script in
  `ui/package.json`), reusing the alias map `UiWorkspace` already derives for
  vitest. `ground serve` then sets `VITE_PUBLIC_PATH` so ViteManifest finds the
  dev server's hot file, and `PAGEFLOW_ROOT_VIEW` so the responder renders
  Pageflow's real layout instead of its minimal fallback shell.

  There is **no proxy**: PHP renders the page and points the browser straight at
  Vite for the modules, which is what the hot file has always been for. Run
  `hkm ground serve .` and `yarn dev` side by side, browse the PHP port, and a
  saved `.tsx` hot-updates.

  Two details are load-bearing. The entries are generated at exactly
  `src/surfaces/{surface}/index.tsx` — the path the Pageflow layout requests by
  default — so nothing has to inject a `viteEntry` prop. And EVERY surface's
  pages are registered in EVERY entry, because the server may render a component
  authored under `site/Pages` onto the admin surface, and the component key
  carries no surface in it.

### Fixed
- **`ground serve` alone 500'd every Pageflow page once the layout was wired.**
  The real layout calls `vite()`, which THROWS when there is neither a hot file
  nor a production manifest — so choosing that layout at startup turned "no
  `yarn dev` running" from a bare-but-valid shell into
  `ViteManifestNotFoundException`. The layout is now chosen PER REQUEST, from
  whether a hot file exists at that moment. Starting or stopping `yarn dev`
  therefore needs no restart of the PHP server either: the next reload just
  takes the other path.
- **The generated vitest setup left `localStorage` undefined on Node 24+.** Node
  ships its own, which shadows the one jsdom provides and is `undefined` unless
  the process was started with `--localstorage-file`. Any component reading a
  stored preference then died on `getItem` of undefined — the shared
  `ThemeProvider` does exactly that, so a page wrapped in it failed to render
  for a reason having nothing to do with the page. The setup now installs a
  working in-memory stand-in, because in a browser localStorage always exists.
- **`ground serve` rendered Pageflow pages with no assets at all.** Pageflow's
  Provider resolves a relative `PAGEFLOW_ROOT_VIEW` against the active project
  root, which under ground is a throwaway workspace containing no layout — so
  the responder fell back to its minimal built-in shell: correct page object,
  correct root element, and not one script tag. The page rendered, the React
  never booted, and nothing reported an error, because an empty shell is a
  legitimate thing to render.

## [1.8.1] - 2026-08-31

### Fixed
- **`ground serve` handed its router an autoloader path that exists in no
  layout**, so every request died before reaching the kernel:
  `Failed opening required '.../modules/ground/src/vendor/autoload.php'`. The
  router `php -S` executes runs in a fresh process per request and so has to
  `require` a composer autoloader itself; the path was built by counting
  directories up from the command's own source file, which named a `vendor/`
  inside `src/`. The command still started and printed `Listening` — the fatal
  was in a different process, on the first request, which is why nothing caught
  it. It now asks where the autoloader ALREADY IN EFFECT lives (two levels above
  the loaded `Composer\Autoload\ClassLoader`), correct by construction in a
  kernel checkout, an installed bundle and a plugin's own `vendor/` alike.
  `ServeTest` now reads the emitted router and asserts the paths it names are
  real — a generated file is executed by something other than the test runner,
  so nothing about it is checked unless it is checked deliberately.

## [1.8.0] - 2026-08-31

### Added
- **`hkm ground` — the plugin developer's bench, as a kernel module.** Developing
  a plugin previously required a project to test it from, which is backwards:
  the plugin is the thing being written and the project does not exist yet.
  `modules/ground` boots ONE plugin on the real kernel — real BootPipeline, real
  route compiler, real dependency graph, real scope isolation — with every port
  bound to a fake and the compiled manifests written to a throwaway workspace.
  Six verbs, no arguments: the plugin is the one you are standing in (`.` says
  so explicitly; a name reaches a different one), resolved by walking up from
  the working directory so it works from `ui/` and `tests/` too.

  - `ground init` — everything a plugin needs to be testable, once: `.gitignore`
    entries first, `phpunit.xml`, a CI workflow, dependencies, a scaffolded
    test, the UI setup, and the database harness. Idempotent, and it reports
    whether each file was WRITTEN or KEPT rather than overwriting an author's.
  - `ground check` — static conformance: manifest drift, undeclared `env()`,
    unbound contracts, access-rule violations. Exits 1 on any error.
  - `ground probe` — boot it and report what compiled.
  - `ground serve` — the real `HttpPipeline` behind `php -S`, against fakes.
  - `ground test` — phpunit, then vitest when the plugin ships page tests.
  - `ground migrate` — see below.

  It is a MODULE, not a plugin: it owns no business domain and extends no
  project. Because every plugin already requires the kernel, every plugin now
  gets `PluginGroundTestCase` with no dev dependency at all, and
  `vendor/bin/ground` without `hkm` on PATH.

- **`ground migrate` — migrations against every database, for real.** A
  migration is the one thing in a plugin that cannot be tested against a fake:
  a fake records SQL without parsing it, and `--pretend` compiles without
  executing, so a statement MySQL accepts and PostgreSQL rejects passes both.
  This connects to actual servers, CREATES its own scratch database per run,
  applies every migration, inspects the schema, then `reset()`s to exercise
  every `down()` — the half that `hkm plugins disable` depends on — and drops
  the scratch database afterwards. It never touches a database anyone
  configured. Drivers that are unconfigured or unreachable are reported as
  SKIPPED with the reason and never counted as passes; `--strict` fails the run
  when any supported database went untested, which is what CI should use.

  Connections come from `ground.databases.json` — written by `--init` straight
  into `.gitignore`, because it holds credentials for servers that exist on one
  machine — or from `GROUND_DB_MYSQL` / `GROUND_DB_PGSQL` / `GROUND_DB_SQLSRV`,
  which override the file so CI needs no file at all.

### Changed
- **`psp` is gone from every name a user sees.** `bin/psp` is now `bin/hkm-cli`;
  the bundler and the upgrade path still install it as `bin/hkm`, so installed
  layouts are unchanged. `[psp]` output prefixes are `[hkm]`, and the global CLI
  calls itself "HKM Kernel CLI".
- **`PSP_GLOBAL_AUTOLOAD` / `PSP_PROJECTS_DIR` are now `HKM_*`.** The old names
  are still READ as a fallback everywhere, and the launcher EXPORTS both — a
  project generated before this release reads `PSP_`, one generated after reads
  `HKM_`, and nothing can tell which it is about to run.
- **Generated project glue is `hkm_*`.** `psp_require_kernel_autoload()`,
  `psp_kernel_home()` and `psp_register_project_autoload()` become `hkm_*` in
  new projects; the managed marker is `[hkm-support:<Folder>]`. The tooling
  reads BOTH spellings, and `hkm plugins` emits whichever name the target
  project actually defines — writing the new name into a project generated
  before this release would produce a config that fatals on an undefined
  function.

### Fixed
- **`hkm --dev` handed PHP the launcher binary.** The CLI path was hardcoded to
  `<root>/bin/hkm`, which in a BUNDLE is the PHP CLI but in the dev monorepo is
  this launcher's own compiled executable — so every `--dev` passthrough died
  with a parse error thousands of lines into a Mach-O file. Resolution now takes
  `bin/hkm` when it IS a PHP script and falls back to `bin/hkm-cli`, reading the
  first bytes rather than trusting the name.
- **`ALTER TABLE` compiled MySQL syntax for every driver** (`modules/let-migrate`).
  Additions were batched into one statement and indexes added with `ADD KEY`,
  neither of which SQLite, PostgreSQL or SQL Server accept; and drops ran
  columns BEFORE the indexes over them, which only MySQL tolerates. A rollback
  written in the correct order was reordered by the compiler into one that could
  not work anywhere but MySQL. Found by `ground migrate` on its first run.

## [1.7.0] - 2026-08-30

### Security
- **A `Host:` header could make one project load another project's `.env`.**
  `DomainResolver` matches the request host against the MACHINE-GLOBAL registry
  (`HKM_USERDATA_DIR/projects.json`), which lists every project on the box by
  absolute path — so a host owned by a *different* project resolved to that
  project's directory, and tier 3 of the cascade read its `.env` with no check
  that it was the application being served. The result was a foreign `APP_KEY`,
  `DB_*` and `SESSION_*` spliced over ours, selected by a header the caller
  controls; with `ENV_CACHE=1` the merged result — our secrets included — was
  then written under *that* project's `var/cache`. Tier 3 is now confined to the
  application root, and a refusal is announced via `error_log` rather than
  silently skipped. The test is CONTAINMENT, not equality, because both layouts
  are legitimate: flat, where the project path *is* the root, and nested, where
  it is `<root>/projects/<name>`. Comparison is done after `realpath()` and with
  an explicit separator on the prefix test, so a sibling sharing a name prefix
  (`/srv/app-backup` against `/srv/app`) is not treated as inside. **When the
  environment loads is unchanged** — still before `Kernel::build()`; only which
  directory tier 3 will read has changed.

### Added
- **`routePolicy.only` — an allowlist for the routes your plugins publish.**
  A plugin owns and declares its routes, and one `hkm plugins install` can add
  thirty of them at once; the only existing control, `routePolicy.disable`,
  SUBTRACTS, so it helps only once you already know a route exists. You cannot
  veto what you were never shown. `Kernel::withRouteAllowPolicy()` (and
  `proj.json` `"routePolicy": {"only": [...]}`) inverts it: when the list is
  non-empty, a plugin route must match a spec or it is never exposed. Two
  asymmetries are deliberate, both so the safer posture is not the harder one to
  adopt — an EMPTY list means "no allowlist" rather than "allow nothing" (which
  would empty an application on upgrade), and an allow spec matching nothing
  does NOT fail the boot (naming routes from a plugin this deployment has not
  enabled is normal in shared configuration), unlike a disable spec. Allow is
  applied before disable, so the two compose: allow a module's whole domain,
  then subtract the handful of its routes you do not want.
- **Route-policy PREFIX specs — `"GET /mail/demo/*"`.** The exact form fails
  OPEN on upgrade: veto five demo routes by exact key and the plugin's next
  release adds a sixth, the five still match, the anti-typo guard is satisfied,
  and the surface grows with nothing to announce it. A prefix keeps covering
  what arrives later, which is the only form that survives a dependency bump.
  Prefixes are method-specific (`GET /admin/*` does not silently also drop the
  POST that mutates) and segment-bounded (`/mail/demo/*` never swallows
  `/mail/demos`). Available to both `disable` and `only`; the exact and
  module-domain forms are unchanged, and a prefix matching nothing still fails
  the boot.
- **`module.json` `"files"` — plain PHP files a module needs loaded.** A plugin
  is loaded by the KERNEL, not by Composer: plugins are symlinked into
  `plugins/` and reached through the PSR-4 `Plugins\` map, so no plugin's own
  `composer.json` is ever read. That is fine for classes and fatal for
  FUNCTIONS — a plugin declaring `"autoload": {"files": [...]}` has declared it
  in the one place nothing looks, and nothing complains until something calls
  one and dies with "Call to undefined function". Projects were hand-patching
  this with a `require_once` in `bootstrap/app.php`, which works exactly once,
  in the one project that noticed. Declared files are compiled into
  `files-manifest.php` and required at boot; a declared file that does not exist
  now FAILS THE BOOT instead of becoming a runtime fatal inside a plugin. When
  `module.json` declares none, the module's own `composer.json`
  `autoload.files` is honoured as a fallback — so existing plugins work with no
  plugin change at all.

### Fixed
- **Plugin event listeners with dependencies were silently dropped.** The
  `EventBus` is constructed once, at materialize, with the `CoreContainer`,
  while listener DEPENDENCIES are bound per request by `Provider::register()`
  into the `ModuleContainer`. Dispatch also gated resolution on `has()`, which
  reports only what is EXPLICITLY BOUND — so an ordinary listener class was
  reported absent and built with `new $listenerClass()`, which throws
  `ArgumentCountError` for anything with constructor arguments, which the catch
  logged as a failed listener. The event was dropped, the cause read like a bug
  in the listener, and projects worked around it by hand-assembling listeners
  (and four levels of a plugin's internals) into `withPorts()` so they would be
  in the core container after all. `EventBus::forContainer()` now gives each
  request and job a view that resolves against its own container, and dispatch
  asks the container before falling back to `new`. Resolution is a strict
  SUPERSET: a listener already bound in core resolves exactly as it did.
- **`BOOT_CACHE` could silently skip a manifest a newer kernel added.** The
  cached-boot check gated on one sentinel manifest, so a cache written by an
  OLDER kernel — whose stamp still matches, because the builder inputs did not
  change — was accepted while a manifest that version never compiled was simply
  absent, and the stage reading it did nothing. The sentinel is now a list, so
  an older cache invalidates and recompiles instead of leaving a new feature
  inert until someone clears `var/cache` by hand. The route allowlist is also
  part of the stamp key: without it, TIGHTENING the allowlist would leave the
  previous, wider route manifest cached — the worst way for a security control
  to fail.
- **`route:list` gained `--unfiltered` and `--plugin`** (in the Commands
  plugin): the inverse of `--filter`, and the one question an audit actually
  asks — what did enabling these plugins expose with no filter in front of it?
  An unfiltered route is not automatically unsafe (a login form, `robots.txt`,
  or a page shell whose data sits behind a filtered endpoint are all
  legitimately unfiltered); it is the set that has to be justified one by one.
- **`hkm plugins enable` now reports the HTTP surface it activates** — how many
  routes the plugin publishes and how many of those run no filter — instead of
  reporting none of them.

### Templates
- Removed a duplicate `HashingPort` binding (the second silently overwrote the
  first) and a dead `PdoDatabase` import.
- The connection pool is no longer built and `warmup()`-ed at bootstrap. Under
  PHP-FPM the bootstrap re-runs on EVERY request, so a pool there opened its
  connections, served one request and was thrown away — strictly more expensive
  than not pooling. It is now a lazy factory, gated on the CLI SAPI (which is
  what OpenSwoole and the queue worker run under).
- `app/worker/run.php` read `WORKER_QUEUE` and `WORKER_MAX_ITERATIONS` with
  `getenv()`, which cannot see a `.env` value because the environment loader
  deliberately skips `putenv()` — so both were silently ignored and every worker
  drained `default`. Now `env()`.
- `app/public/index.php` resolves the domain EXPLICITLY instead of reading the
  `$domain` the bootstrap happened to leave in scope. `require` shares scope, so
  the old form worked until the bootstrap returned early or renamed the
  variable — at which point `ResolveStage` falls back to the RAW `Host` header
  for `route_host`, the value the client controls. This matches what the
  OpenSwoole entry point already had to do per request.
- The process timezone is pinned explicitly (`APP_TIMEZONE`, default `UTC`).

## [1.6.1] - 2026-08-30

### Fixed
- **Essential modules never reached a queued job.** `HttpPipeline` passed its
  essentials into `OnDemandLoader`; `WorkerLoop` built its loader with none, and
  `Kernel::materialize()` had no way to hand them over. So a module the project
  declared app-wide in `proj.json` `"essentials"` was app-wide for requests and
  **absent from every job** — and for an essential that rebinds a port per scope
  (tenancy rebinding `DatabasePort`) the failure is silent rather than loud: the
  binding still resolves, just to the wrong connection. The worker now registers
  essentials into every job container and seeds their domains into the job's
  graph, so their transitive `requires[]` come with them — the same two steps
  `LoadStage` performs for a request. A job whose class the manifest does not
  know now also gets a container rather than the bare `CoreContainer`, since
  "essential" means every unit of work; an application that declares no
  essentials keeps its exact previous behaviour, including that fallback.
  The class→domain mapping both surfaces need moved to
  `DependencyGraphCalculator::domainsFor()`; a private copy in each pipeline is
  how they drifted apart in the first place.
- **`APP_DEBUG` meant two different things in one file.** `ErrorStage::isDebug()`
  parsed the value with `FILTER_VALIDATE_BOOL` while `publicError()` compared it
  `=== 'true'`. With `APP_DEBUG=1` the HTML debug page — stack trace and source
  excerpt — was served to anything sending `Accept: text/html`, while every JSON
  response still masked its message as "An internal error occurred.". One flag,
  two behaviours, and the more revealing of the two was the one that engaged.
  There is now one `isDebug()`, used by both; `FILTER_VALIDATE_BOOL` is the
  surviving parse because it is what every other kernel flag uses
  (`HttpPipeline::flag()`), so `1`, `on`, `yes` and `true` mean the same thing
  throughout. It also now reads through `env()` rather than `$_ENV`/`getenv()`:
  the environment loader deliberately skips `putenv()`, so `getenv()` is not the
  source of truth for a `.env` value. **Note the direction of the change** — with
  `APP_DEBUG=1` the JSON path now reveals exception messages, which is what the
  flag was asked for; `APP_DEBUG` unset or falsy masks them exactly as before.

## [1.6.0] - 2026-08-29

### Added
- **`Kernel::withWorkerSecret()` — the queue can finally be an authenticated
  channel.** `WorkerLoop` has always carried a signature check, but the kernel
  had no way to give it a key: `$signingSecret` defaulted to `''`, was never
  passed at construction, and there was no builder method. In every deployment
  that has ever run, the check was dead code and the worker executed whatever it
  was handed. A queue is an input channel — whoever can write to it is calling
  into the application — so this closes a hole, not a nicety. Defaults to
  `JOB_SIGNING_SECRET` and stays OFF when that is unset, preserving today's
  behaviour. It deliberately does **not** fall back to `APP_KEY`: that would
  switch verification on for every existing application at once and reject every
  job already in flight, since no `QueuePort` adapter signs by default. Turning
  it on is a two-sided change — roll it out producer-first, teaching the adapter
  to stamp `JobPayload::signatureFor()` at `push()` time.
- **Graceful worker shutdown, a memory ceiling, and per-job timeouts.** There
  was no `pcntl` anywhere in the kernel, so SIGTERM — what every process
  supervisor and container runtime sends to stop a worker — killed PHP outright,
  including in the window between `handle()` returning and `ack()` removing the
  message. A job that had already run its side effects came back on the next
  boot and ran them **again**. The loop now traps SIGTERM/SIGINT/SIGQUIT,
  finishes the job it is on, resolves its ack/release/fail, and exits.
  `run()` takes a `memoryLimitMb` so a supervised worker exits between jobs
  rather than being OOM-killed inside one, and a job's declared `timeout` is
  enforced with `pcntl_alarm` — best effort, since SIGALRM is dispatched between
  opcodes and cannot preempt a job blocked inside one long query.
- **`Request::withAttributes()`** — set several attributes in a single new
  instance. Every `with*()` deep-clones all seven parameter bags, so a chain of
  them pays that price once per link. `ResolveStage` attaching `route_entry`,
  `route_params` and `target_service` is one logical step that cost three full
  clones of a request nothing had read yet: **10.02 µs → 3.57 µs, 64% less**.
- **`SecurityVerdict::allowWithIdentity()`** — allow while carrying an identity
  that is not yet attached to a request. `allow()` reads the identity back *off*
  a request, forcing a layer that has just resolved one to clone the entire
  request so the constructor can read a single property.

### Fixed
- **`BOOT_CACHE` never hit for the essentials shape the docs recommend.**
  `Kernel::build()` computed `buildHash()` twice — before and after
  `resolveEssentialModules()`, which rewrites `essentials` from proj.json's
  DOMAINS (`tenancy.routing`) into provider CLASSES. So the stamp was written
  under one hash and read under another, and every request recompiled all ten
  manifests **and** rewrote the stamp on top of the recompile it had failed to
  skip — measurably *worse* than leaving the flag off. Measured on a three-route
  application: **2604 µs → 39 µs per request under PHP-FPM.** The hash is now
  taken once, from the raw builder inputs; the derived class list rides in the
  stamp's payload, never its key. `BootStampTest` tests the stamp in isolation
  and could not see this, so `KernelBootCacheTest` builds twice through the real
  `Kernel::build()` and watches the manifest inode.
- **A job payload that failed verification was silently deleted.** The check
  returned `skipped()`, which `processWithPort` then **acked** — removing the one
  piece of evidence that something is writing to your queue. A misconfigured
  producer and an active attacker were indistinguishable, and both looked like
  nothing happening at all. An unverifiable payload now raises
  `RejectedJobException`, goes through the `ErrorPipeline`, and is dead-lettered
  via `fail()`. It is never retried: a signature that does not verify will not
  verify on the second attempt.
- **`retry` and `timeout` in `module.json` compiled to nothing.**
  `CompileJobManifestStage` read `handler`, `queue`, `module` and `solves` and
  dropped the other two, so every job in every application shared one hardcoded
  exponential strategy and ran unbounded — while its manifest said otherwise. A
  declaration that compiles to nothing is worse than no declaration: it reads as
  a guarantee. Both are compiled through now and honoured per job, including the
  `"retry": 5` shorthand; an unknown strategy falls back rather than failing the
  boot, and `"max": 0` is raised to 1 (a job that can never run is never what it
  meant).
- **`hkm run` ignored its own documented default of `./`.** An `args.len <= 2`
  guard printed usage and exited 2 before the resolver ever ran, contradicting
  the command's module docblock, its help text, and the `resolveRoot()` call
  below it — which already handled an empty target. It bit `hkm run --dev`
  hardest: `--dev` is stripped before command parsing, so that invocation
  arrived as exactly `["hkm", "run"]` and failed, while adding any unrelated flag
  (`--port=8000`) got past the count and worked perfectly — making the failure
  look like it was about `--dev`, or about the directory, rather than about how
  many words were typed. Resolution now belongs entirely to `resolveRoot()`, and
  a bare `hkm run` outside a project names the actual problem instead of dumping
  a usage screen that does not mention it.
- **The Homebrew bump job failed a release that had already published.** Its PR
  fallback pushed the bump branch, then called `gh pr create` — which the API
  refuses unless *Settings → Actions → General → "Allow GitHub Actions to create
  and approve pull requests"* is on, and it is off by default. The step exited
  non-zero, so v1.5.0 shipped correctly with every asset in place while the run
  was marked failed. Both blocked paths now degrade to warnings that name the
  branch, a ready-made compare link, and the two settings that make the bump
  fully automatic. The release itself was never at risk; only the report was.
- **The documented Homebrew install did not work as written.** Homebrew 6
  refuses to load a formula from a third-party tap until it is trusted, and it
  refuses at `brew install` rather than at `brew tap` — so the two-line
  instruction appeared to succeed and then failed with "Refusing to load formula
  … from untrusted tap". `brew trust alfacode-team/hkm` is now part of the
  documented sequence, in the README and in the formula's own header.

### Changed
- **A job signature now covers the whole envelope, not just `data`.** Signing
  `data` alone left `jobClass` — the field that decides WHICH CODE RUNS —
  unauthenticated. Capturing one legitimately signed envelope and swapping its
  class for any other `JobContract` was enough; nothing about that required
  forging a signature, only reusing one. The material is now
  `jobId | jobClass | queue | maxAttempts | canonical(data)`. `attempts` is
  deliberately excluded: the driver increments it on every `release()`, so
  covering it would invalidate a job on its first retry — `maxAttempts` is signed
  instead, so the retry budget cannot be widened in transit. The payload is
  canonicalised (associative keys sorted at every depth, list order preserved)
  because a driver round-tripping the envelope through JSON is under no
  obligation to keep key order, and an unstable input makes an HMAC reject its
  own legitimate messages. **No migration is required**: verification was
  unreachable before this release, so no deployment has signed payloads in
  flight. `JobPayload::signatureFor()` is the one implementation both producer
  and verifier use.
- **`SecurityGateway` no longer clones the request on its final layer.** The
  clone existed so `SecurityVerdict::allow()` could read the identity back off
  it, and `SecurityStage` then cloned a second time to put that identity on the
  request the pipeline actually carries — so for the documented CSRF-then-Auth
  stack, where the last layer is the one that authenticates, a whole request copy
  was built and read once. A later layer still sees an earlier layer's identity;
  only the final layer takes the shortcut. **4.17 µs → 0.87 µs, 79% less.**

## [1.5.0] - 2026-08-28

### Added
- **Homebrew formula (`HomebrewFormula/hkm.rb`).**
  `brew tap alfacode-team/hkm https://github.com/AlfaCode-Team/hkm-kernel &&
  brew install hkm` — `php` and `composer` arrive as formula dependencies, and
  the Gatekeeper quarantine dance disappears entirely. This repository doubles
  as its own tap (Homebrew reads a `HomebrewFormula/` directory in any tapped
  repo), so there is no second `homebrew-hkm` repo to keep in sync. The formula
  consumes the same universal Mach-O the other macOS paths get rather than
  building from source: the launcher is pinned to a Zig *dev* toolchain that
  Homebrew's stable `zig` cannot compile. It reshapes the `.app` into the
  `libexec/bin` + `libexec/lib/hkm-kernel` pairing the launcher already
  self-locates against, and resolves `vendor/` by running the kernel's own
  `install.sh` against the PHP Homebrew just installed.
  - The `bin/` entry points are wrapper scripts, not symlinks — the same
    `_NSGetExecutablePath` reasoning as `install-macos.sh`, plus they default
    `HKM_USERDATA_DIR` to `~/.local/share/hkm`. Without that the project
    registry defaults to `<kernel>/projects/projects.json` *inside the Cellar*,
    which `brew upgrade` deletes wholesale.
  - `tools/homebrew-bump.sh` repoints the formula at a release, run by a new
    `homebrew` job in the release workflow. A tap formula pins one tarball by
    digest, so a stale one does not fail loudly — it silently installs the
    previous version. The digest is only knowable after the assets exist, so the
    job runs post-publish and lands its commit on `main` directly where the
    token allows it, else as an automatic pull request — `main` here requires
    reviews, and without the fallback the bump would simply be dropped. It
    never fails the workflow: the release is already out by then, and failing
    would only misreport a good release as broken.

### Changed
- **The macOS install is user-local by default — no root.** `install-macos.sh`
  put `HKM.app` in `/Applications` and escalated to `sudo` whenever that was
  not writable, which inverted on macOS the promise `tools/install.sh` makes in
  its own header on Linux: *no root, nothing written outside your home*. It now
  defaults to `~/Applications` — a first-class macOS location that Finder and
  Launchpad both show — and `--system` opts into `/Applications` as the only
  path that ever asks for a password. `--user` forces the home location.
  - An existing install is **updated where it is**. Without that, a plain
    re-run on a machine with `/Applications/HKM.app` would have left it in
    place and shadowed it with a second copy in `~/Applications`, leaving two
    launchers and `PATH` order alone to decide which `hkm` runs.
  - `--uninstall` sweeps **both** locations unless a scope is named. Removing
    only the one a given run resolved would leave a machine still answering
    `hkm` after printing "Removed."

### Fixed
- **`hkm doctor` and `hkm version` described a machine that does not exist on
  macOS.** `install_scope` modelled only the Debian/tarball pair, so both
  commands listed `/opt/hkm-kernel` and `~/.local/lib/hkm-kernel` as "not
  installed" beside a perfectly good bundle, and `hkm version` reported
  `scope: neither — a checkout or a custom prefix` for a stock install on the
  line below a table that had just marked it as the user scope. The module now
  models the scopes each platform's installer actually writes — on macOS
  `~/Applications/HKM.app` and `/Applications/HKM.app` — so `detect`,
  `scopeOf` and `Scope.how()` are right for every command that asks. The
  pre-1.4 legacy user root is no longer probed on macOS, where nothing ever
  wrote it. `hkm upgrade --user` / `--system` now select those two locations,
  while a bare `hkm upgrade` still updates the bundle it is running from — so a
  custom `HKM_APPDIR` install is updated rather than shadowed by a second copy
  in the canonical spot. The chosen root is passed down to the installer
  instead of being resolved a second time, which is what previously let the
  announced target and the written one differ.
- **`hkm version` called the wrapper that runs it a shadowing install.** Same
  wrapper blindness already fixed in `hkm doctor`, and the check now shares the
  same helper (`util.leadsTo`) rather than a second copy of the comparison.
- **A macOS upgrade could destroy the project registry.** `install-macos.sh`'s
  wrappers did not pin `HKM_USERDATA_DIR`, so the registry defaulted to
  `<kernel>/projects/projects.json` — inside the bundle that `hkm upgrade`
  replaces from an archive shipping its own default `projects.json`. Every
  registered project would have gone on the next update, warned about only by a
  `doctor` hint suggesting you pin it by hand. The wrappers now default it to
  `~/.local/share/hkm` and create it, matching the Homebrew formula.
- **`hkm upgrade --user` on macOS installed system-wide.** The macOS branch
  ignored the requested scope entirely and fell back to `/Applications`, so a
  command asking for a user-local install wrote outside `$HOME` — while the
  "Target" section above it named `~/.local/lib/hkm-kernel`, a third path that
  was neither. macOS installs are `.app` bundles, so `install_scope`'s
  Debian/tarball pair describes nothing that exists there; upgrade now reports
  and acts on the bundle it actually self-locates into, defaulting a fresh
  install to `~/Applications`. It also creates the destination (absent on a
  fresh account) and refuses on an unwritable directory *before* downloading,
  naming the no-root alternative — discovering that halfway through `tar`
  leaves a partly replaced bundle.
- **macOS: every child process the launcher spawns failed with
  `error.FileNotFound`.** `hkm` and `hkm-config` built their `std.Io.Threaded`
  instance with `.init(page_allocator, .{})`, leaving `InitOptions.environ` at
  its `.empty` default. Zig resolves a bare command name against the `PATH`
  held by the *Io instance* — not the `environ_map` handed to each spawn — so
  with no environ it fell back to `Threaded.default_PATH`
  (`/usr/local/bin:/bin/:/usr/bin`). On Linux that works by accident, since a
  distro `php` lands in `/usr/bin`; on Apple Silicon nothing Homebrew installs
  is on that list, so `php`, `composer`, `git`, and `tar` were all unreachable.
  The symptom was maximally confusing: `hkm doctor` printed
  `php  /opt/homebrew/bin/php` and then, one line later, "could not execute the
  PHP binary". Every PHP passthrough command (`hkm list`, `hkm new`, `hkm run`)
  was equally dead, making a macOS install non-functional even when it reported
  success. Both entry points now pass `.{ .environ = init.environ }`, which also
  fixes TTY/colour detection, and `HKM_PHP_BIN=/full/path/to/php` is no longer
  needed as a workaround.
- **`install-macos.sh` aborting on the first download with `REPO: unbound
  variable`.** The progress line interpolated `$REPO…` — a bare variable
  followed directly by a multi-byte `…`. macOS `/bin/sh` is bash 3.2, whose
  parser is not multi-byte-aware and swallowed the `…` bytes into the variable
  name, producing an unbound-variable abort under `set -u`. This hit *every*
  macOS user of the default (auto-download) path, since it fires before
  anything is fetched. Braced as `${REPO}`. `install.sh` carried the identical
  line and is fixed too — it survives only because `/bin/sh` is dash on most
  Linux distros.
- **Every `sudo hkm …` on macOS silently lost its configuration.** `SUDO_USER`
  was resolved to a hardcoded `/home/<user>` in two places
  (`lib/userconfig.zig`, `lib/install_scope.zig`), which is not merely
  non-native on macOS: `/home` there is an autofs automount (`auto_home`,
  `nobrowse`), so the path cannot even be created. Reads found nothing, so
  `sudo hkm --dev` lost `HKM_DEV_HOME`, `HKM_KERNEL_HOME` and
  `HKM_USERDATA_DIR`; `sudo hkm version` reported no user install on a machine
  that had one; `sudo hkm uninstall` looked for the user's files under `/home`
  and left them behind; and `sudo hkm-config set-kernel-home …` failed with a
  bare `error: Unexpected`. Home is now reconstructed per platform
  (`util.sudoUserHome`), and the tests assert the platform's convention rather
  than the Linux spelling that let this look covered. `hkm-config`'s setters
  also report an unwritable config file with the path and the key instead of a
  raw Zig error.
- **`hkm-config check` under `sudo` pinned root's registry into your config.**
  `ensureUserdata` read `env.HOME` while `userconfig.path` honoured
  `SUDO_USER`, so the two disagreed about whose home this was — and the value
  that got written was root's. Every later plain `hkm` run then pointed at a
  registry under `/root` (or `/var/root`) it cannot read. Both now resolve home
  the same way. This half was wrong on Linux too.
- **`hkm upgrade` on macOS was a silent no-op that nested a second bundle.**
  The extraction target was three `dirname()` calls off the kernel root, which
  lands on `HKM.app/Contents` — but the tarball's top-level entry is `HKM.app/`,
  so tar unpacked a whole second bundle at `HKM.app/Contents/HKM.app` and left
  the real kernel untouched. `install.sh` then re-resolved the OLD tree and the
  command printed "updated." The target is now found by walking up to the
  `.app` component (`appContainerDir`), which is independent of nesting depth
  and install prefix, and only the `HKM.app` member is extracted so the
  archive's `install-macos.sh` no longer lands in `/Applications`.
- **`hkm upgrade` did not know Homebrew, or its own limits, on macOS.** A
  Cellar install is replaced wholesale by `brew upgrade`, so unpacking a bundle
  into it is undone at best; it is now detected and refused up front — before
  any download, and before the scope machinery prints a plan for a kernel that
  is not the one running. A layout that is neither a `.app` nor a Cellar (a
  portable tree, or an `HKM_KERNEL_HOME` pin) is refused too rather than
  unpacked somewhere invented.
- **`isSystemBinDir` claimed Intel Homebrew's bin as the system install.** It
  is a `.deb` concept — "a launcher here belongs to the system package, whose
  kernel is `/opt/hkm-kernel`" — and `/usr/local/bin` is exactly where Homebrew
  installs on an Intel Mac. It now returns false on macOS, where no `.deb`
  exists for it to be true of.
- **Downloads went to a hardcoded `/tmp`.** They now honour `$TMPDIR`, falling
  back to `/tmp`. macOS gives each user a private, auto-cleaned `TMPDIR`; the
  artifact name is entirely predictable, so a world-writable `/tmp` is a file
  another user on a shared machine can pre-create.
- **`hkm doctor` giving advice that breaks a wrapper-based install.** Both
  macOS install paths reach the launcher through a wrapper script, so the
  binary's own directory is deliberately never on `PATH`. Doctor judged that by
  directory alone and reported "on PATH: NO" on an install that worked, then
  advised adding the real directory — which for Homebrew is the *version-scoped*
  Cellar path, so following it breaks at the next `brew upgrade`. It now
  recognises a wrapper that execs this launcher, which also stops it calling
  that wrapper a shadowing copy. Separately, a self-contained install (Homebrew,
  `HKM.app`, a portable tarball) no longer draws "no kernel installed in either
  scope — `hkm upgrade --user` installs one": that would build a second,
  competing kernel arbitrated by nothing but `PATH` order. Finally, the userdata
  dir is now read from the environment rather than from `config.env` alone —
  `registry.zig` consults the environment first and `userconfig.load()` folds
  the file into it, so the file was only ever part of the answer, and an
  exported `HKM_USERDATA_DIR` was reported "not pinned" while actively working.
  The row now also says which of the two pinned it.
- **`--help` on both installers printing past the end of the help text.**
  The `sed -n` ranges in `usage()` overran their comment blocks:
  `install-macos.sh` printed a dangling `WHY A WRAPPER SCRIPT…` heading and its
  underline, and `install.sh` printed a literal `set -eu` as if it were help.

## [1.4.3] - 2026-08-28

### Fixed
- **`install.sh` / `install-macos.sh` crashing with `unbound variable`.** Both
  installers' PATH hint used `${SHELL##*/}`, which throws under `set -u`
  whenever `$SHELL` isn't exported in the invoking environment — unlike
  `$HOME`, POSIX doesn't guarantee it, and it's commonly absent under
  `curl | sh`, cron, and some IDE task runners. Guarded with `${SHELL:-}` and
  matched by suffix instead, so a missing value now just falls through to the
  generic PATH-hint case instead of aborting the whole install.

## [1.4.2] - 2026-08-28

### Added
- **`tools/install-macos.sh`** — a macOS-specific installer. Previously
  `tools/install.sh` (Linux-only auto-download) simply refused to run on
  macOS with no working alternative documented anywhere, leaving `HKM.app`
  users to hand-discover that it needs the Gatekeeper quarantine flag cleared
  and a `PATH` entry before `hkm` runs at all. The new installer downloads
  (or accepts a local) `hkm-kernel-<version>-macos-universal.tar.gz`, swaps
  `HKM.app` into `/Applications`, clears `com.apple.quarantine`, and wires
  `hkm`/`hkm-config` onto `PATH` via a tiny `exec` wrapper script rather than
  a symlink — `_NSGetExecutablePath` is not guaranteed to resolve through a
  symlink the way Linux's `/proc/self/exe` does, and the launcher self-locates
  its kernel relative to its own executable path, so a symlink risked it
  silently finding the wrong kernel (or none). Shipped as its own release
  asset (`install-macos.sh`) and bundled inside the macOS tarball itself,
  mirroring how `install.sh` ships with the Linux one.

## [1.4.1] - 2026-08-28

### Fixed
- **`hkm upgrade --user` / `--system` crashing on a self-upgrade** — the
  tarball's `tools/install.sh` replaced `bin/hkm` and `bin/hkm-config` with a
  plain `cp`, which truncates and writes INTO the existing file. Since the
  process running the upgrade IS that exact binary, the kernel it's running
  under refuses with `cp: cannot create regular file '.../hkm': Text file
  busy` — the same failure `hkm upgrade --local` was fixed for previously, just
  never carried over to this installer. Now stages each binary beside its
  target and `mv`s it over, so the running process keeps its old (unlinked)
  inode and the next invocation picks up the new build.

## [1.4.0] - 2026-08-28

A project's `plugins/`, `var/*` and `userdata/storage/*` are gitignored on
purpose — plugin source is fetched from its own git remote, and `var/`/
`userdata/` are runtime state, not source. That leaves a project pulled onto a
new machine (a teammate's clone, a fresh server, CI) missing all three, unable
to boot until someone reconstructs them by hand.

### Added
- **`hkm install [path|name]`** — brings a cloned/pulled project up to a
  runnable state in one command: registers it in the kernel registry;
  recreates `var/logs`, `var/cache/manifests`, `var/tmp`, `var/locks`,
  `var/sessions`, `var/queue` and `userdata/storage`; creates `.env` from
  `.env.example` and generates `APP_KEY` if either is missing or empty (never
  touches a key that is already set); runs `composer install`; then fetches
  every plugin the project's own `app/bootstrap/app.php` wires — the same
  fetch-and-lock step `hkm new` runs right after scaffolding, now shared via
  `lib/plugin_provision.zig` instead of duplicated. Every step past directory
  creation has a `--no-*` flag.
- **`hkm install --production` / `--owner=<user>[:<group>]`** — correct
  permissions AND ownership on a server, not just "writable". `--production`
  tightens `var/`/`userdata/` to `0750`/`0640` (no "other" access) instead of
  the dev defaults `0775`/`0664`; it deliberately does not guess an owner.
  `--owner` recursively `chown`s both directories to the account your web
  server / PHP-FPM pool actually runs as (`user`, `user:group` and `:group`
  all work, passed straight through to the system `chown`) and reports a
  failed chown per-directory rather than swallowing it — unlike chmod, a
  production ownership fix that silently didn't happen is worse than one that
  says so. `HKM_PROD_OWNER` sets a default so a deploy environment does not
  have to repeat `--owner=` on every run.

## [1.3.3] - 2026-08-18

Follows 1.3.2 within a day, and the theme is narrower: 1.3.2 fixed *which*
kernel a command acts on, this one fixes *how* commands talk to the shell around
them, plus a full uninstall. An audit of the Zig toolchain drove it — every item
below was reproduced against the shipped `--release=small` binary.

### Added
- **`hkm uninstall`** — removes every hkm install on the machine (both kernels,
  both pairs of launchers, the pre-1.4 user kernel, `~/.config/hkm` and the
  shared plugin store) and deregisters the `.deb` from dpkg, while keeping **your
  projects and the project registry**. Those two are protected by construction,
  not by a filter: every path it can delete is computed from the install layout,
  so a project directory cannot enter the plan at all; and `projects.json` +
  `platform.json` are rescued out of a kernel tree into the userdata directory
  *before* anything is deleted, so the registry survives even when its only copy
  was inside the tree being removed. `--dry-run` prints the plan and exits;
  system paths are reported rather than silently skipped when not root.

### Changed
- `hkm doctor` and `hkm version` share one PATH lookup with the launcher
  passthrough (`util.findOnPath`). Three private copies of "which binary would
  actually run" is three chances to disagree.
- **CI actions moved off the deprecated Node 20 runtime.** `upload-artifact`
  v5→v7, `download-artifact` v5→v8, `codeql-action/upload-sarif` v3→v4 and
  `action-gh-release` v2→v3 all declared `node20`, which the runners were
  already forcing onto Node 24. A `.github/dependabot.yml` now watches the
  `github-actions` ecosystem weekly and groups the bumps into one PR, so the
  next runtime deprecation arrives as a reviewable change rather than a notice
  in the log of a workflow that still passes.

### Fixed
- **Command output went to stderr, so nothing could be piped.** The whole
  `prompt` renderer used `std.debug.print`, which writes to stderr — so
  `hkm list > projects.txt` produced an empty file and a command's results were
  indistinguishable from its errors. Results (`intro`/`section`/`item`/`ok`/
  `muted`/`note`/`table`/`outro`) now go to **stdout**; `err`/`warn` and every
  interactive prompt stay on **stderr**. This was found once before and fixed a
  single function wide (`banner.printShort`); the cause was in the shared
  renderer all along.
- **ANSI escapes were emitted unconditionally and `NO_COLOR` was ignored**, so
  colour codes landed in redirected output, log files and CI transcripts.
  Colour is now decided per stream from the rule `tools/install.sh` already
  applied: off when `NO_COLOR` is set, when `TERM=dumb`, or when that stream is
  not a terminal.
- **Tables truncated to 80 columns when redirected.** `termCols()` falls back to
  80 whenever the `ioctl` fails — exactly the non-TTY case — so piping cut the
  end off every long path, with the `…` as the only clue. Truncation now applies
  only when stdout really is a terminal.
- **A mistyped command printed a raw Zig error.** Anything not handled natively
  is forwarded to the PHP CLI, and a spawn failure propagated out of `main` as
  `error: FileNotFound` — no filename, no mention of PHP, no pointer to
  `hkm doctor`. The three causes (no PHP, no kernel CLI, an unknown command) are
  now told apart and each names its own fix.
- **Unknown flags were silently ignored, which inverted a destructive command.**
  Every command parsed the flags it knew and dropped the rest. The token most
  likely to be misspelled is the one that makes a command safe, so
  `hkm uninstall --dryrun --yes` parsed as "no dry run, and don't ask" and
  deleted the install without a prompt. `uninstall` and `upgrade` now reject
  anything they do not recognise before acting on anything they do.
- **`projects.json` and `plugins.lock.json` were written non-atomically.**
  `writeFile` truncates before writing, so a process killed part way through — or
  a full disk — left a truncated registry rather than the previous one. Both now
  write a sibling temp file and `rename()` over the target, the same pattern
  `install.sh` and the launcher install already used.
- **Every unknown long option crashed the CLI parser.** `php-io-cli`'s
  long-option branch recorded a different array shape than its two siblings, and
  `rejectUnknownOptions()` reads the key it omitted — so the feature meant to
  suggest a correction raised `TypeError: suggestOption(): Argument #1 ($name)
  must be of type string, null given` on every unknown `--flag`. Fixed upstream
  (php-io-cli `b1dd657`) rather than pinned back, so the handling stays in.
- **`hkm uninstall` could destroy the registry it promises to keep** (found in
  review). Two holes: `HKM_USERDATA_DIR` may point INSIDE a deletion target —
  `/opt/hkm-kernel/projects` is the obvious case — so the plan listed it under
  "Will KEEP" and deleted its parent moments later; and `rescueRegistry`
  swallowed every write failure, so a failed rescue was followed by the delete
  anyway while the command reported success. It now refuses the first layout
  outright and aborts before removing anything if the rescue fails. Rescued
  files are written atomically.
- **Output fixes that had gaps of their own** (found in review): `hkm-config
  print` still wrote the config to stderr; a line longer than 8 KiB fell back to
  `std.debug.print` and silently changed stream; remediation text printed after
  an error went to stdout, splitting one message across two streams;
  `writeFileAtomic` used a fixed temp name two processes could collide on;
  `findOnPath` skipped empty `PATH` entries, which POSIX defines as the current
  directory; the passthrough blamed a missing PHP for a missing kernel CLI; and
  `--` ended flag VALIDATION but not flag PARSING, so `hkm upgrade -- --system`
  still selected the system scope.
- **A failed `.deb` install could still report success.** The fallback path
  treated `apt-get -f install` exiting 0 as evidence the package had landed, but
  it exits 0 whenever it finds nothing to repair — so a `dpkg -i` that failed for
  any non-dependency reason (a truncated download, a corrupt `.deb`) was reported
  as "updated" with the previous kernel still installed. The dependency repair is
  now followed by a second `dpkg -i`, and that result alone is the verdict.
- **`prompt.item` padded by byte count**, so a key containing any multi-byte
  glyph shifted its description column left — a single `→` misaligned the row by
  two. It now measures display width using the helper already written for
  `table()`.

## [1.3.2] - 2026-08-17

Fixes a class of failure that made installing or upgrading on a machine with an
existing install appear to do nothing. A machine can hold BOTH a system install
(`.deb` → `/opt/hkm-kernel` + `/usr/bin`) and a user install (tarball →
`~/.local`); the CLI did not model that, and every symptom below followed from
the same gap.

**If you are upgrading from 1.3.1 or earlier, the old launcher cannot install
the user scope.** Install it from the release instead — the fixed `hkm upgrade`
takes over from there:

```sh
curl -fsSL https://github.com/AlfaCode-Team/hkm-kernel/releases/latest/download/install.sh | sh
hkm version          # shows every install and which one your PATH runs
```

### Added
- **`hkm version` reports every install on the machine**, not just the launcher's
  own compile-time stamp: the kernel version in each scope (read from that
  kernel's `composer.json`), the launcher serving it and the version IT was built
  as, and an arrow on the one this invocation resolves. It also names the states
  that make a later "my upgrade did nothing" report inevitable — another `hkm`
  earlier on `PATH`, a kernel with no `vendor/`, a stale config pin. `hkm
  --version` is unchanged and still prints one line for scripts.
- **`hkm upgrade --user` / `--system`** to force a scope. Without either, the
  target is chosen from privilege — root → system, otherwise → user — so
  `sudo hkm upgrade` and `hkm upgrade` are two predictable commands rather than
  one command whose target depends on machine state.
- **`hkm-config unset <KEY>`**, for clearing a stale `HKM_KERNEL_HOME`.
- `hkm doctor` gained an **Installs** table: both scopes, their versions and
  whether each has resolved dependencies.

### Changed
- **Kernel resolution ranks sources by how specific they are to the invocation**
  (`tools/src/lib/kernel.zig`): an exported `HKM_CLI_PATH` / `HKM_KERNEL_HOME`,
  then self-location relative to the launcher's own binary, then a
  `config.env` pin, then `/opt/hkm-kernel`. The pin was previously checked
  first. It still applies wherever self-location genuinely fails — a custom
  prefix — but no longer overrides an install sitting next to the binary.
  A launcher in a system bin directory (`/usr/bin`) claims `/opt/hkm-kernel` at
  the self-location step, since no relative probe can reach it from there.
- **`hkm upgrade --user` installs to `~/.local/lib/hkm-kernel`**, matching
  `install.sh`, instead of `~/.local/share/hkm/kernel`. The old path sits outside
  every self-location probe, so it could only ever be reached through a
  machine-wide pin — which is what created the cross-scope hijack below. An
  install left at the old location is detected and reported, not silently used.
- **`install.sh` removes a redundant or superseded `HKM_KERNEL_HOME` pin**
  rather than repointing it. A repointed pin is still read by every launcher on
  the machine; no pin lets each one find its own kernel. A pin aimed at a genuine
  custom layout is reported and left alone. It also lists the installs already
  present with their versions, and prints `Version: old -> new` when it finishes.
- **`hkm-config check` no longer pins `HKM_KERNEL_HOME` for a self-locating
  layout** — writing one on behalf of whichever install ran it last is how the
  shared pin came to exist. It removes one that has become redundant.
- `hkm upgrade --local` obeys the same scope rule (non-root installs to the user
  scope, creating it if absent) and installs the launcher into that scope's `bin`
  directory rather than always `/usr/bin`.
- The scaffolded `kernel-autoload.php` tries `~/.local/lib/hkm-kernel` before
  `/opt/hkm-kernel`, so a project run under PHP-FPM or systemd resolves the
  kernel its owner actually manages. The pre-1.4 user path is still tried.

### Fixed
- **One install silently ran the other's kernel.** `~/.config/hkm/config.env` is
  read by every `hkm` on the machine, and `HKM_KERNEL_HOME` was checked before
  self-location — so whichever installer wrote that pin last redirected the other
  install too. A `.deb` launcher would report its own version while running a
  kernel out of the user's home, and upgrading either scope could not move the
  number on screen.
- **`hkm upgrade` could not update a user install on Linux.** It only ever
  fetched the `.deb` and shelled out to `sudo apt-get`, despite the user-local
  tarball being the documented default since 1.3.1. Because `PATH` usually
  resolves `~/.local/bin` before `/usr/bin`, the command reported success and the
  very next invocation ran the old launcher unchanged. The user scope now
  installs from the tarball via its own `install.sh`, with no `sudo` anywhere in
  that path.
- **Upgrade decisions used the wrong version.** `hkm upgrade` compared the
  LAUNCHER's compile-time stamp against the latest release tag, then went on to
  replace a KERNEL somewhere else — two numbers that differ exactly when the
  launcher on `PATH` belongs to the other scope. Versions are now read from the
  kernel being replaced, and the command names the other scope when it is also
  behind instead of reporting an unqualified "you are on the latest version".
- **A `--local` install could never report what it was.** It copied the
  checkout's `composer.json`, which carries no `version` field by design, so
  `hkm version` read "unstamped" forever and the next upgrade had nothing to
  compare. The `git describe` version is now recorded as semver build metadata
  (`1.3.1-2-g34abb2c` → `1.3.1+2.g34abb2c`), which Composer accepts and which
  semver excludes from precedence — a change of spelling, not of meaning. A
  release build still stamps the exact tag or nothing.
- A `--system` upgrade run without root now says so once, up front, with the
  command that works, instead of failing one permission error at a time. The
  system path no longer prefixes `sudo` unconditionally, which broke on the
  containers and CI images where a system install is most useful and `sudo` is
  frequently absent.

## [1.3.1] - 2026-08-12

Supersedes 1.3.0, which was tagged from a commit that never reached `master`
(the branch had advanced remotely between the build and the push). Tags are
immutable in this repository, so 1.3.0 was left in place rather than moved —
it builds, but it predates the `php-io-cli` pin below. **Use 1.3.1.**

### Added
- **Domain lists.** `domain` / `subdomain` now take either a string or a LIST,
  at all three levels — module-wide (`routeDomain` / `routeSubdomain`), group,
  and route. A project serving several hosts can pin a group to "these three and
  not that one" instead of duplicating the group per host. The domain is still
  part of the route KEY, and a route grouped under a host the project does not
  serve is still rejected at boot.
- **Plugin env seeding.** Enabling a plugin writes the environment it declares
  in `module.json` `config[]` straight into `.env`, in three shapes: a documented
  default is written ACTIVE, a required key with no default is written active but
  EMPTY (so the boot failure points at a line you can see), and an optional key
  with no default is written COMMENTED. Previously that list was discoverable
  only from a boot stack trace, one variable per attempt.
- **A user-local install that needs no root.** Linux releases now ship a portable
  tarball alongside the `.deb`; `tools/install.sh` unpacks kernel and launcher
  entirely inside `$HOME` and writes nothing outside it. Published with the
  release assets, so `curl … | sh` works without a checkout. The `.deb` remains
  for multi-user machines and CI images.
- **Scaffold support for `@pageflow/admin`** (Pageflow v1.1.0): a three-state
  theme provider (`{ theme, resolvedTheme, setTheme, toggle }` with a "system"
  default that keeps following the OS), the sidebar CSS variables the shell
  consumes, and a globbed `ui/admin/nav.ts` navigation registry. Both scaffold
  surfaces now wrap their tree in `AppErrorBoundary`.

### Fixed
- **`modules/php-io-cli` pinned back to its last loadable commit.** The newer
  pointer merged two parallel implementations of unknown-option handling and kept
  both, declaring `AbstractCommand::$unknownOptions` twice — a fatal at class
  load, so every command built on `AbstractCommand` died, not just the test that
  surfaced it. Only the pointer is reverted; which implementation is canonical is
  php-io-cli's call.

### Changed
- `hkm doctor` reports which install is actually in use, and whether a stale
  `HKM_KERNEL_HOME` pin in `~/.config/hkm/config.env` is overriding it — the
  failure that otherwise presents as "my changes do nothing".

## [1.2.0] - 2026-08-12

### Added
- **Route groups.** `groups[]` in `module.json` / `proj.json` states a `prefix`,
  `filters`, `requires`, `name` prefix and `domain` once for every route inside;
  groups nest (max depth 16). Module-wide `routePrefix` / `routeFilters` /
  `routeRequires` / `routeName` / `routeDomain` / `routeSubdomain` do the same for
  a whole file. Expanded at BOOT into ordinary flat routes — zero request-time cost.
- **Domain grouping.** A route may declare the host it answers on
  (`"domain": "africavoting.local"`, `"domain": "*.example.com"`, or a bare
  `"subdomain": "api"`). The domain is part of the route KEY, so one project can
  answer `GET /` differently per host. Ungrouped routes stay global; a bare
  subdomain answers on that label of every domain. A declared host is validated
  against `proj.json` `"domains"`.
- **Parameter types `path` and `enum(a|b)`, and optional `{id?}`.** `path` is a
  traversal-safe catch-all (`any` is unchanged and still has no guard);
  `enum` members are `preg_quote`d, so no regex can be injected from JSON.
- `HEAD` requests are served by the `GET` route (`ROUTE_HEAD_FALLBACK`), with the
  body stripped. Opt-in `405 Method Not Allowed` + `Allow`
  (`ROUTE_METHOD_NOT_ALLOWED`) and trailing-slash policy (`ROUTE_TRAILING_SLASH`).
- **`BOOT_CACHE`** — `Kernel::build()` skips recompiling manifests that are already
  current. Under PHP-FPM the boot pipeline previously ran on *every request*
  (~2 ms, ~150 KB of writes for ~130 routes); with the cache that becomes ~0.02 ms.
  Off by default; clear `var/cache/manifests/` on deploy.
- `route()`, `signed_route()` and `url()` global helpers; `UrlGenerator` bound in
  the `CoreContainer`. Absolute URLs follow the route's own domain group.
- `signed` route filter (SecurityFilters) — enforces a `signed_route()` link
  declaratively, the URL counterpart to `hmac`.
- Two derived manifests beside `route-manifest.php`: `route-index.php` (the
  matcher-ready index) and `route-names.php` (the name index `UrlGenerator` reads).
  Both optional at runtime — every consumer falls back to the flat manifest.

### Fixed
- **Captured route parameters are percent-decoded and re-validated against their
  type.** `/files/..%2F..%2Fetc%2Fpasswd` no longer satisfies `{name}`, and
  `/users/Jos%C3%A9` now reaches the controller as `José` rather than `Jos%C3%A9`.
- Route patterns are anchored with the `D` modifier — a trailing newline in the
  request path no longer satisfies `$`.
- Literal path text is `preg_quote`d, so `/feed.xml/{id}` no longer matches
  `/feedXxml/1`.
- Signed-URL verification compares the query byte-for-byte instead of round-tripping
  it through `parse_str()`, which rewrote `.`, ` ` and `[` in parameter names and
  made some legitimately signed URLs impossible to verify.
- `UrlGenerator` supports a repeated placeholder (`/a/{id}/b/{id}`), which
  previously reported the second occurrence as a missing parameter.
- `resolveEssentialModules()` no longer re-reads every `module.json` a second time
  during `build()`.

### Changed
- Route filter stages are resolved once per worker instead of being reconstructed
  on every request; filter specs, the handler split and the dependency-graph key
  are precompiled into the manifest.
- Dynamic routes are bucketed by their first literal path segment, so a request
  tests only the patterns that could match its prefix.
- These now FAIL THE BOOT instead of compiling into a route that silently never
  matched: a path not starting with `/`, a duplicated or PCRE-invalid capture name,
  a handler without exactly one `@`, a filter alias no `Provider::boot()`
  registered, and a route domain absent from `proj.json` `"domains"`.
- `RouteCatalog::publicPaths()` takes an optional `$domain` — the default is
  unchanged (shared routes only).

### Docs
- `docs/Sentinel-Routing-Guide.pdf` — a practical, example-driven routing manual.

## [1.1.0-beta.1] - 2026-08-07

First **installable** pre-release of the 1.1.0 line. `1.1.0-dev.2` and
`1.1.0-dev.3` are withdrawn — see below.

### Fixed
- **`composer install` aborted on every machine that took `1.1.0-dev.2` or
  `-dev.3`.** The build stamps its version into `composer.json`, and
  `1.1.0-dev.N` is not a valid Composer version: Composer's `dev` suffix takes
  no counter. `composer install` refuses to run at all on an unparseable
  version, so the package unpacked and then failed to resolve its dependencies.
  The stamper now validates and skips rather than writing something Composer
  rejects, and this release is named `-beta.1`, which Composer accepts — so the
  version marker the native distribution needs is actually present again.
- The stamper trimmed `v` from both ends of the version, so any version ending
  in `v` lost it — `1.1.0-dev` became `1.1.0-de`, the one pre-release form
  Composer does accept.

### Note on upgrading from 1.0.21
A 1.0.21 client has no pre-release filter: it strips the suffix, sees
`1.1.0 > 1.0.21` and offers this automatically. That filter ships **in** this
release, so the behaviour self-corrects after one upgrade. If you took
`1.1.0-dev.2` or `-dev.3` and the install reported a composer schema error,
upgrading to this release repairs it.

## [1.1.0-dev.3] - 2026-08-07

Re-cut of `1.1.0-dev.2` from `main` rather than `master`, so the artefacts
include the PHPStan work that landed with #107. Contents are otherwise
identical — see `[1.1.0-dev.2]` below for the full list.

### Fixed
- **`ProcessLocalLock` could not write its own lock table.** The registry was
  typed as an anonymous `object{locks: ...}` shape, whose properties PHPStan
  treats as read-only, so every write was an error against a type that
  described the shape but never named the one class satisfying it.
- PHPStan is green again: the project scaffolding that binds to plugin
  contracts is scoped out of analysis here, since those plugins are
  deliberately not dependencies of the kernel. It is analysed in a project that
  has installed them.

## [1.1.0-dev.2] - 2026-08-07

Development pre-release. Published so the new tooling can be exercised against
real projects before a stable 1.1.0; `hkm upgrade` will NOT offer it unless you
ask for it with `--pre`.

### Added
- **Plugins install from git.** `hkm plugins install|uninstall|versions|outdated|lock`
  fetch a plugin from its own repository, and `hkm plugins enable` now installs a
  missing plugin instead of wiring it into the bootstrap by name and failing at
  boot with a class-not-found. Installs resolve to a TAG, never a branch.
- **`plugins.lock.json`** records the remote, tag, commit and kernel version for
  every installed plugin, so an install is reproducible and reviewable.
  `hkm plugins lock` restores a project to exactly what it records.
- **Kernel compatibility gate.** A plugin declares `"kernel": "^1.0"` in its
  module.json and an incompatible pairing is refused at install time rather than
  surfacing at request time as a missing method on a contract.
- **Translation catalogue cascade.** `CompileLangManifestStage` compiles every
  plugin's `lang` declaration into `lang-manifest.php` using the same
  project-first priority model as views, so plugins can finally ship messages.
  Groups MERGE across the cascade, so overriding one key does not require
  copying the rest.
- **English + French catalogues** for every plugin with user-facing text
  (validation, auth emails, OAuth consent/device/admin, tenancy admin, user
  screens and the verification email).
- **`hkm upgrade --local`** installs the local checkout over the installed
  kernel, for testing a kernel change against real projects without cutting a
  release.
- **Memory inspector** wired into the CLI: `--mem` prints per-command
  allocation stats and leak backtraces, `HKM_MEM_STRICT` turns a leak into a
  non-zero exit for CI.
- `zig build test` step (there was none) and `zig build stamp` to write the
  build version into composer.json for the native distribution.

### Fixed
- **Releases published with no binaries attached.** This repository has
  immutable releases enabled, which forbid attaching assets after publishing;
  the workflow published first and uploaded second, so every artifact it built
  had nowhere to go. Assets now attach while the release is a draft, which is
  published afterwards. (v1.1.0-dev.1 was withdrawn for this reason — it exists
  as a burned version number and was never installable.)
- **`**` array-repeat was removed in Zig 0.17**, so the memory inspector's
  border drawing failed to compile under the pinned toolchain that every release
  is built with, while compiling fine on 0.16.
- **PHPStan had been unable to run since the plugin decoupling** — it still
  analysed a `plugins` path the kernel no longer has, and died before reading a
  single file.
- **Deferred cleanup never ran.** Every command exited via `std.process.exit`,
  which skips defers, so `threaded.deinit()` and the arena teardown never
  executed and no end-of-run reporting was possible.
- **`--help` was broken in five commands.** `hkm discover --help` ignored the
  flag and ran a full registering scan; `cli`/`worker` printed help and exited
  2; `run` could not distinguish `--help` from bad arguments; `new`/`update` had
  no handling at all.
- **`hkm --version` wrote to stderr**, so `VERSION=$(hkm --version)` returned an
  empty string despite the function documenting itself as being for scripted use.
- **A `git describe` build sorted below its own tag.** "1.0.21-138-gbdbbf34" was
  read as a pre-release of 1.0.21, so a build made after v1.0.21 was treated as
  older than it and refused plugins it could run.
- **A pre-release tag was treated as the latest release**, which would have
  pushed a dev build to every stable user on `hkm upgrade`.
- `hkm upgrade` queried the pre-rename repository name and only worked via
  GitHub's redirect.
- Release-mode builds inherited the debug allocator's `never_unmap` and
  `retain_metadata`, neither of which belongs in a shipped binary.

## [1.0.21] - 2026-07-22

### Changed
- **Rebranded to HKM Kernel.** The CLI banner (`hkm version`) now renders the HKM
  block-letter art and reads "HKM Kernel · Gated Demand Architecture"; the debug/error
  page and CLI exception header are branded **HKM** (was "Sentinel"); the global-kernel
  autoload error prefix is now `[HKM]`.
- **README rewritten as a guided document** — leads with Purpose, project goals, and an
  honest "done vs. cooking" status map, followed by install and usage. Adds the HKM hero
  banner and points at the new public guides.

### Added
- **Public architecture guides under `docs/guides/`** — a curated, reader-facing set of
  layer-by-layer guides (kernel, modules, plugins, security, data access, and more), with
  an index. The internal AI-context source stays private.

### Fixed
- **Security-layer docs corrected to match the code.** The guides no longer describe a
  kernel `FirewallLayer` / `RateLimiterLayer` (which do not exist) — the kernel ships only
  `CsrfTokenLayer`; authentication comes from the Auth plugin (`JwtAuthLayer` /
  `PersonalAccessTokenLayer`), and rate-limiting / IP-filtering are SecurityFilters route
  filters (`throttle` / `shield`).

### Merged
- Integrates edge features, CLI commands, and security updates from #36.

## [1.0.20] - 2026-07-22

### Added
- **`hkm module` command** for managing first-party kernel packages (the
  `modules/` submodules: bind-it, php-io-cli, let-migrate, http) — inspect,
  and update the pinned package set from one CLI entry point.
- **`alfacode-team/http` as a first-party package dependency** (`^1.0`;
  dev-master inside the monorepo, `v1.0.0` for stable releases). The http
  submodule is pinned at its latest master.

### Changed
- **Pageflow stages refactored and consolidated** — the SPA-bridge pipeline
  stages are simplified into fewer, clearer units.
- **Open-source readiness** — license, composer package metadata, and a
  `.env.example` added; issue/PR templates, CODEOWNERS, and required-reviewer
  configuration for `main`.

### Fixed
- **`MigrateListCommand`** parent wiring repaired and the **`OutboxWriter`**
  port contract corrected.
- **CI analysis gates** — PHPStan level-5 config + baseline made a blocking
  gate (optional Swoole/OpenSwoole coroutine calls ignored); CodeQL, Semgrep,
  and `composer audit` wired in.

## [1.0.19] - 2026-07-21

### Added
- **Edge reuses & updates an existing nginx SNI stream splitter.** When both nginx
  and Apache run and the host already declares a `map $ssl_preread_server_name`
  splitter (located via `nginx -T`), Edge no longer writes a second, conflicting
  `stream {}` block. It emits only the internal backend vhosts AND **merges the
  platform's public domains into the existing `map` in place** — inside a marked,
  idempotent sub-block, leaving hand-written entries untouched and never
  duplicating a domain. New `StreamConfigWriter`; `EDGE_REUSE_STREAM` (default on),
  `EDGE_STREAM_BACKEND` (default `nginx_backend`).
- **Force a single-server strategy with no fallback.** `edge:apply --nginx-only` /
  `--apache-only` (and `edge:status` preview) bypass host auto-detection;
  `EDGE_FORCE_STRATEGY` sets a deploy default.
- **Behind-SNI-router awareness.** The nginx-only vhost now listens on the internal
  backend port (e.g. 444) instead of `:443` when the host runs an SNI stream router
  that already owns `:443` — auto-detected, or forced via `EDGE_BEHIND_SNI_ROUTER`
  / pinned with `EDGE_NGINX_SSL_PORT`. Prevents nginx failing to start with
  "Address already in use". The `:80→HTTPS` redirect still targets the public port.
- **Configurable CORS, TLS pinning, method guard and deny lists** for generated
  vhosts: `EDGE_CORS` (off/allowlist/wildcard — wildcard opt-in, allowlist echoed
  via a `$http_origin` map), `EDGE_SSL_PROTOCOLS`/`EDGE_SSL_CIPHERS`/
  `EDGE_SSL_STAPLING`, `EDGE_ALLOWED_METHODS`, `EDGE_DENY_DIRS`.
- **`plugins/Edge/USAGE.md`** — full command + environment reference.

### Fixed
- **CLI parser rejects unknown/misspelled options** instead of silently ignoring
  them (e.g. a typo'd `--tsl=both` no longer produces the wrong config with a zero
  exit). In a script/CI it exits non-zero with a Damerau-Levenshtein "did you
  mean?" suggestion; on an interactive terminal it auto-applies the obvious
  correction with a visible notice. Launcher-injected globals stay tolerated.
- **`--tls=both` emits the port-80 redirect block** (with ACME/Let's-Encrypt
  HTTP-01 passthrough before the redirect) alongside the `:443` block.
- **Security/CORS headers are no longer dropped inside location blocks.** Header
  emission is centralised so every location that declares an `add_header` re-emits
  the full set — headers now land on real app/API responses, not just static
  paths.
- **DEVELOPMENT profile emits short-lived HSTS** (`max-age=300`, no
  `includeSubDomains`, never `preload`); production keeps long-form HSTS with
  `preload` opt-in.
- **`/nginx-status` is dev-only** — removed from production, where the SNI stream
  proxy makes `allow 127.0.0.1` world-open.
- **Production denies source maps.** `.map` is added to the deny list (not merely
  dropped from the static-asset rule, which `location /` would still serve via
  `try_files`); development keeps serving maps for debugging.
- **Deny rules are ordered before the static-asset regex** and directories use
  `^~` prefix locations, so a denied path (e.g. `vendor/composer/installed.json`)
  can no longer be served through a whitelisted extension.
- **Per-site access/error logs are emitted in production** (previously dev-only,
  silently falling back to the global log).
- **IPv4/IPv6 listeners are consistent** — `listen [::]:443 ssl` now mirrors the
  `:80` block.
- **Production static-asset regex drops `map`/`json`**, and explicit TLS
  protocol/cipher pinning + session settings are emitted for every TLS listener;
  `error_log … debug` is opt-in (`EDGE_NGINX_DEBUG_LOG`), default `warn`.

## [1.0.18] - 2026-07-20

### Added
- **`hkm plugins recover [proj]` — rebuild a lost/drifted `var/plugin-assets.json`
  (aliases `rebuild` / `reindex`).** Reconstructs the plugin-assets manifest from
  ground truth: for every plugin ENABLED in the project bootstrap it records the
  published assets that actually exist on disk, healing a manifest that was
  deleted, truncated, or fell out of sync. It copies nothing (use
  `hkm plugins update` to re-publish physically-missing assets) and preserves any
  migration `batch` already recorded, since batch numbers cannot be derived from
  the filesystem. `--dry-run` (`-n`) previews the rebuild; unresolvable enabled
  plugins are reported and skipped. Implemented natively in Zig.

### Changed
- **`hkm discover` now restores each project's gitignored runtime folders.**
  After locating a project it ensures `var/logs`, `var/cache/manifests`,
  `var/tmp`, `var/locks`, `var/sessions`, `var/queue` and `userdata/storage`
  exist — a freshly cloned or moved project is usually missing them, which would
  otherwise fail at boot. `--dry-run` reports how many are missing without
  creating them; a real run creates them (idempotent — an already-complete
  project reports nothing).

## [1.0.17] - 2026-07-20

### Added
- **`hkm discover [root]` — find projects on disk and register them (alias
  `hkm scan`).** Walks a directory tree, finds every folder holding a
  `proj.json`, and upserts each into the kernel registry (`projects.json`) with
  its name, version, ABSOLUTE path, and domains read straight from that project's
  own `proj.json`. The bulk counterpart to `hkm update <path>` (one project):
  use it to adopt projects scaffolded with `--no-register`, cloned from git, or
  moved on disk. Reports each match as `new` / `moved` / `up-to-date` against the
  current registry; `--dry-run` (`-n`) previews without writing; `--depth=N`
  (default 4) caps descent. Skips `vendor`, `node_modules`, `var`, `.git`,
  `dist`, `zig-out`, `.zig-cache` and dotfolders, and stops descending once a
  folder is identified as a project root. Implemented natively in Zig (no PHP
  required), reusing the same registry resolver as `new`/`update`/`list`.
- **`TENANCY_CONTROL_PLANE` — serve a super-admin host with Tenancy enabled.**
  `Tenancy::boot()` previously registered `TenantContextStage` unconditionally,
  which made a central control-plane deployment unservable: every request either
  500'd (route did not load Tenancy, so `TenantIdentifier` was unbound and the
  stage threw) or 404'd (loaded, but no tenant resolves on an admin host). Set
  `TENANCY_CONTROL_PLANE=true` and the `after.load` hook is skipped, so
  `DatabasePort` stays on central. Everything else the plugin publishes — the
  registry, connection resolver, admin/membership/invitation services and the
  `tenant:*` provisioning commands — is unaffected. Defaults to **false**, so a
  tenant-serving deployment cannot lose tenant isolation by omission.

### Changed
- **`tenant:migrate` is scoped to the calling project by default.** It now
  migrates only the tenants recorded in that project's `var/tenants.json`,
  instead of every active tenant in the registry. Several projects may share one
  central registry, and a sibling's tenant is encrypted with that project's
  `APP_KEY` — so it surfaced on every run as a spurious "Could not decrypt
  payload (invalid key or tampered data)" failure. Pass `--all` for the previous
  fleet-wide behaviour; a project with no `var/tenants.json` still migrates every
  active tenant, so single-project deployments are unchanged. Skipped tenants are
  reported rather than silently dropped.

## [1.0.16] - 2026-07-18

### Added
- **TLS modes for `edge:apply`.** `--tls=ssl|none|both` (plus `--no-ssl` as an
  alias for `none`) picks how each vhost terminates TLS: HTTPS only, plain HTTP
  on `:80`, or `:80` that 301-redirects to `:443`. `--ssl-cert` / `--ssl-key`
  override the certificate paths per run. Default comes from `EDGE_TLS_MODE`
  (`ssl`), so existing behaviour is unchanged.
- **Cache profiles derived from `APP_ENV`.** `local` / `development` →
  DEVELOPMENT (nothing is browser-cached: HTML, the front controller and every
  asset are `no-store`, so a rebuild is picked up without clearing the browser
  cache); `production` → PRODUCTION (dynamic responses stay uncached,
  fingerprinted assets get `expires 1y` + `public, immutable`). Anything
  unrecognised falls back to DEVELOPMENT — never production. The profile is
  written into the file as a `# HKM Edge cache profile: …` banner.
- **Environment flags on `edge:apply` / `edge:service`.** `--local` (alias
  `--dev`), `--development` / `-d`, and `--production` set `APP_ENV` for the
  run. They are command-scoped, not launcher-global.
- **OpenSwoole runtime.** A project can now set `"edge": { "runtime":
  "openswoole" }` in its `proj.json` and Edge renders nginx as a reverse proxy
  instead of a PHP-FPM vhost: a dedicated `upstream` (least_conn, `max_fails` /
  `fail_timeout`, keepalive pool, multiple workers via `"ports": [9501, 9502]`),
  a `$connection_upgrade` map, a separate `/ws` WebSocket location with long
  timeouts, an optional `/health` endpoint, and Cloudflare's `CF-Connecting-IP`
  forwarded upstream. Static assets are still served straight off disk.
- **`edge:service` command.** Generates the systemd unit (or supervisor program
  block with `--supervisor`) that keeps a project's OpenSwoole server alive.
  `--write[=dir]` writes it out; PHP-FPM projects are skipped since php-fpm
  already supervises those workers. PHP binary, entry script, port and worker
  count are configurable.
- **Response compression.** `EDGE_COMPRESSION=auto` (default) prefers Brotli
  when the server actually supports it and falls back to gzip — resolved per
  server from nginx's `ngx_brotli` build and Apache's loaded `mod_brotli`, so an
  Apache-only host no longer inherits nginx's answer. Brotli mode also emits a
  gzip block for clients without `br`.
- **HSTS.** Emitted only for the TLS modes (`ssl` / `both`), never for plain
  HTTP, with configurable `max-age`, `includeSubDomains` and `preload`.
- **Optional http-context prelude** (`EDGE_HTTP_PRELUDE=1`, off by default):
  the `log_format`, `limit_req_zone` / `limit_conn_zone` and Cloudflare
  `set_real_ip_from` ranges that the vhost directives depend on. Off by default
  because re-declaring a zone that already exists in `nginx.conf` is a
  duplicate-definition error.

### Changed
- **Cache mode is no longer inferred from the kernel mode.** Nothing in vhost
  generation reads `HKM_DEV` any more — the cache profile comes from `APP_ENV`
  alone, so choosing which kernel to run against (`hkm … --dev`) and choosing
  how assets are cached are independent. `dev_vhost` defaults to "follow the
  cache profile"; set `EDGE_DEV_VHOST` to force it either way.
- **All generated paths derive from the project root.** The vhost records its
  provenance (`# HKM Edge project root: …` / `public root: …` / `swoole root:
  …`) and the OpenSwoole entry script now defaults to `app/swoole/index.php`
  relative to the project root — matching what `hkm run <project> --swoole`
  actually executes (it previously defaulted to a `bin/server.php` that no HKM
  project has).
- **Security headers are repeated inside `location` blocks that set their own
  `add_header`.** nginx drops every inherited `add_header` as soon as a location
  adds one, which silently stripped `nosniff` / `X-Frame-Options` /
  `Referrer-Policy` / HSTS from static assets and the front controller.
- Static assets resolve only under the public root; a miss is a hard `404` and
  is never forwarded to the application.

### Fixed
- **Generated nginx failed `nginx -t`.** The PHP-FPM vhost nested `location =
  /index.php` inside `location ~ \.php$`, which nginx rejects ("location … is
  outside location …"), so `edge:apply` could never pass its own config test.
  Replaced with the flat front-controller pair (`location = /index.php` for
  FastCGI, `location ~ \.php$ { return 404; }` for everything else).
- **`.well-known` was denied, breaking ACME/Let's Encrypt.** A blanket
  `location ~ /\.` shadowed the later negative-lookahead rule, so HTTP-01
  challenges 404'd and certificates could not be issued or renewed.
- **Apache vhosts failed `apachectl configtest`.** `ServerTokens` is a
  server-level directive and is rejected inside `<VirtualHost>`; it is no longer
  emitted (`ServerSignature` / `LimitRequestBody` are valid there and remain).
- **Apache no longer emits directives for modules that are not loaded.** The
  loaded module set is probed from `apachectl -M`, and HSTS (`mod_headers`) and
  compression (`mod_filter` + `mod_brotli` / `mod_deflate`) degrade to whatever
  the host supports instead of failing the config test.

## [1.0.15] - 2026-07-17

### Fixed
- **Edge now serves local (`.local`/`.test`) domains in dev.** The
  `EDGE_LOCAL_IN_SERVER` flag was defined but never read, so a project whose
  domains are all local rendered an empty vhost (header comment only). Dev mode
  (`hkm … --dev`, which exports `HKM_DEV=1`) now folds local domains into the
  generated nginx/Apache vhost automatically — `hkm cli -p <project> --dev
  edge:apply` produces a working local site with no extra flag. A production
  (non `--dev`) run still keeps local domains out of the server config (they
  resolve through DNS); `EDGE_LOCAL_IN_SERVER=true` forces local-in-server
  outside dev. Local domains continue to sync to `/etc/hosts` in both cases.

## [1.0.13] - 2026-07-17

### Added
- **Edge plugin (`Plugins\Edge`, solves `edge.routing`).** Generates this host's
  web-server front config from the platform's registered domains and adapts to
  what is actually running: nginx **SNI stream splitter** (raw-TLS `ssl_preread`
  routing to nginx `:444` / Apache `:8443`) when both run, else a plain
  **nginx-only** or **Apache-only** vhost. Project-aware: one vhost per project
  (docroot `<project>/app/public`), served via **PHP-FPM** or **OpenSwoole**
  (configurable per project in `proj.json` `"edge"`). The **run-env** the
  launcher exports (`APP_ENV`, `HKM_KERNEL_HOME`, `HKM_DEV_HOME`,
  `HKM_USERDATA_DIR`, `PSP_GLOBAL_AUTOLOAD`, `PSP_PROJECTS_DIR`) is passed through
  into each vhost so FPM workers boot the correct kernel. The PHP-FPM socket is
  auto-resolved to the **CLI PHP version** (multi-PHP hosts). Local (`.local`/
  `.test`) domains are excluded from the server config and synced to `/etc/hosts`
  (dev only, `--dev` required; never duplicates an existing entry). CLI:
  `edge:status`, `edge:apply`, `edge:hosts` (default-scoped to the current
  project, `--all` for the whole registry). See `plugins/Edge/README.md`.
- **`PSP_PROJECTS_DIR` is now exported by `hkm run` / `hkm cli`** — resolved to
  the same project registry the launcher uses (`HKM_USERDATA_DIR` → `PSP_PROJECTS_DIR`
  → `HKM_KERNEL_HOME/projects`), so the kernel and plugins read one registry
  without re-deriving it. `--dev` also exports `HKM_DEV=1` as an explicit marker.

### Fixed
- **Frontend build output path.** Vite wrote hashed assets + manifests to
  `<project>/public_html/build/`, but the docroot and `ViteManifest` both use
  `<project>/app/public` — so built assets landed outside the web root and were
  never found. The frontend template now builds to `app/public/build/`.
- **`hkm … --dev` under `sudo`.** The launcher read its config from root's home
  (`/root/.config/hkm/config.env`) and lost `HKM_DEV_HOME`; it now honours
  `SUDO_USER` and reads the invoking user's `config.env`, so `sudo hkm … --dev`
  resolves the dev kernel.

## [1.0.12] - 2026-07-16

### Changed
- **Bundle dependencies pinned to the PHP 8.4 series (not `>= 8.4`).** The
  Debian `.deb` `Depends`/`Recommends` now use the versioned `php8.4-*`
  packages instead of the unversioned `php-cli (>= 8.4)` meta-package — which
  would also let PHP 8.5+ satisfy the dependency. The docstring and Windows
  `INSTALL.txt` wording changed from "PHP >= 8.4" to "PHP 8.4". The runtime is
  now locked to the 8.4 line, not "8.4 or newer".

## [1.0.11] - 2026-07-16

### Added
- **proj.json `"essentials"` — project-declared global modules.**
  `Kernel::withEssentialModules()` now accepts module DOMAINS as well as
  provider class-strings; domains resolve to providers at `build()` and an
  unknown domain fails the boot. `EntryHelpers::projectEssentials()` reads the
  new key and the scaffold bootstrap appends it — which plugins are global is
  now a per-project deployment decision, not a code edit. Session-cookie apps
  declare `auth.identity` + `user.management` here so `SessionAuthStage`
  resolves logins on every page.
- **Boot-time `requires[]` validation.** `CompileServiceManifestStage` now
  FAILS the boot on any module.json `requires` entry that matches no registered
  module's `solves` (previously dropped silently — a typo or a plugin missing
  from `withModules` surfaced only as an unbound-contract error at request
  time). Port/contract class names no longer belong in `requires[]`.
- **let-migrate tenant resolver support classes** (ported to scaffolded
  projects): `DatabaseTenantResolver` + `CentralTenantRegistry` + `Dsn` read
  the tenant fleet from the central `tenants` table — `tenant:status` /
  `tenant:migrate` and request routing share ONE registry.
- **Display identity in the `pageflow_auth` prop.** `PageflowAuth::resolve()`
  now shares the non-sensitive display fields off the `Identity` — `username`,
  `fullName`, `email`, `avatarUrl` — so the browser `useAuth()` renders the
  real name/email/avatar instead of the raw user id. The `PageflowAuth` TS
  type + guest default gain the fields.

### Changed
- **STRICT tenant routing — no unscoped passthrough (BREAKING).**
  `TenantContextStage` now 404s any request that resolves no tenant (cookie
  hint first — principal-bound, guests included — then the `TENANCY_MODE`
  identifier). Every served host must be assigned to a tenant
  (`tenant:host:add`); control-plane code pins the central connection
  explicitly. The remembered-tenant cookie's user binding is now actually
  enforced (no cross-user replay).
- **Essential modules load their transitive `requires[]`.** Essential domains
  are seeded into every request's dependency graph (previously an essential
  registered alone and its dependencies were silently missing). Each module
  still registers exactly once per request.
- **Tenancy module `requires` trimmed to `["database.management"]`** — the
  always-on stage path. Its selection/admin/invitation/host routes now carry
  `auth.identity` / `user.management` / `audit.trail` as route-level
  `requires[]`, cutting the every-request graph from 13 modules (~135µs) to 2
  (~15µs) in a Tenancy-essential project.
- **One `Provider::requires()` convention.** All plugin providers now mirror
  module.json domains (the single source of truth the kernel reads); the
  `ModuleContract` docblock documents the convention.
- **Per-worker loading caches**: `LoadStage` memoizes resolved dependency
  graphs; `OnDemandLoader` caches provider instances (providers are stateless
  by contract).
- **Auth-required browser navigations redirect to login.** `RequireAuthStage`
  now sends a full page load OR a Pageflow SPA navigation (detected via the
  `X-Pageflow` header) to `/login?redirectTo=…` instead of a raw JSON 401;
  genuine API/fetch callers (JSON expected, no `X-Pageflow`) still get the
  machine-readable 401. The original path rides along as `redirectTo`.
- **MySQL sessions pinned to UTC.** `MySQLConfiguration` sets
  `time_zone = '+00:00'` (via `MYSQL_ATTR_INIT_COMMAND` + `initStatements`, so
  it survives auto-reconnect) — `NOW()` / `CURRENT_TIMESTAMP` and `TIMESTAMP`
  read-back are now unambiguously UTC, matching the PHP-side UTC clock.

### Fixed
- **Settings plugin required the non-existent `database.query` domain** (now
  `database.management`) — the Database module was silently absent from its
  graph; caught by the new boot-time validation.
- Scaffold template comments taught wrong `solves` values
  (`database.query`, `crypto`, `i18n`, `commands`).

### Security
- **SiteSEO JSON-LD stored XSS.** `Schema.php` now encodes structured data with
  `JSON_HEX_TAG` so a `</script>` in user-controlled content can't break out of
  the `<script type="application/ld+json">` block.


## [1.0.10] - 2026-07-14

### Added
- **Display identity on the kernel `Identity`** — new best-effort fields
  `username`, `email`, `fullName`, `avatarUrl`. `AuthService` fills
  username/email from the central user store at issuance when the caller
  doesn't supply them; they ride as OIDC claims (`preferred_username`,
  `email`, `name`) on JWTs — rebuilt statelessly by `JwtAuthLayer` — and as
  session keys (`auth.username/email/name/avatar`) for session logins,
  remember-me resurrection and `GET /auth/me`. `fullName` comes from the
  TENANT `user_profiles` table, so only tenant-scoped credentials carry it.
- **Post-login "previous page" redirect.** The Session plugin's
  `StartSessionStage` now records the last eligible page view (GET + 2xx,
  HTML navigation or Pageflow page object; auth/OAuth/API/asset paths exempt —
  extend with the new `SESSION_PREVIOUS_EXEMPT` env) under
  `StartSessionStage::PREVIOUS_URL`. On successful `POST /auth/login` the
  redirect target is: an explicit `redirectTo` on the request (query/body) →
  the recorded page (pulled one-time) → `/`. Browser POSTs get a 302; AJAX
  callers get `redirectTo` in the JSON payload. Every candidate passes an
  open-redirect guard (relative paths only). SocialAuth's web callback honours
  the same recorded page before `SOCIAL_AUTH_SUCCESS_REDIRECT`.
- **User: published `TenantProfileReaderContract`** — tenant `user_profiles`
  display reads (`fullName(userId, tenantId)`), implemented by
  `TenantProfileProvisioner` in pinned-repository or per-call resolver mode;
  best-effort, never throws. `UserDTO` gains `fullName`, `avatarUrl` and
  `permissions`; `UserProfile::fullName()` composes first + last.
- Base controllers (`ApiController`, `ViewController`) now compose
  `InteractsWithSession`, as documented — `sessionGet/put/pull`, `flash`,
  `csrfToken` and friends are available on every controller.

### Changed
- **Tenant selection decomposed (tenancy ≠ authentication).**
  `MembershipService` is control plane only: `selectTenant()` re-verifies the
  seat, audits, and returns the verified `TenantSummary` — it no longer mints
  tokens and lost its Auth dependency. `TenantController` is the composition
  point: it mints the `tnt` token via `AuthServiceContract` (with `roles` and
  the `name` claim via `TenantProfileReaderContract`) and builds the
  `TenantSelection` response. Response shape is unchanged.
- **Tenant-scoped auth data now rides the per-request `DatabasePort`.** Auth's
  personal-access-token + device-session repositories, Audit's `audit_log`,
  OAuth2's server tables and SocialAuth's `social_identities` resolve the
  request connection (tenant-rebound by `TenantContextStage`) instead of
  pinning the central connection; their migrations moved to each plugin's
  `database/tenant-template/`. User, Tenancy control plane and Auth refresh
  tokens stay pinned to central.
- `UserServiceContract::find()` gains `bool $isAuth = false` — issuance-time
  lookups by Auth skip the self-or-permission check (the request Identity is
  still guest during login).

### Fixed
- **Login hang (30s `max_execution_time`)** — a container resolution cycle
  `AuthService → UserService → MembershipService → AuthService` recursed
  forever. Fixed twice over: the Auth provider resolves the user store through
  a lazy closure, and the selection refactor removes the cycle's closing edge.
- Remember-me resurrection fataled when the user had no tenant (nullable
  `tenantId` passed to `startSession()`).
- `UserDTO` declared a readonly property with a default value (PHP fatal on
  every load); `permissions` is now a promoted constructor parameter.

## [1.0.9] - 2026-07-13

### Added
- **Audit plugin (`audit.trail`)** — the single owner of the shared central
  `audit_log` table. User, Feedback and Tenancy no longer write the table
  themselves; they require `audit.trail` and record through the published
  `AuditServiceContract` (actor/tenant auto-filled, JSON log line + best-effort
  persistence — an audit write never breaks the action it records).
  `AuditReaderContract` adds keyset-paginated queries + retention purge.
- **Auth: device sessions, mobile auth and OTP password reset.** New routes:
  `GET/DELETE /auth/sessions[/{id}]` + `POST /auth/logout-other-devices`
  (device-session listing/revocation backed by the new tenant `auth_sessions`
  table), `POST /auth/mobile/{login,register,logout}` (token-first mobile flow),
  and `POST /auth/password/{forgot,verify-otp,reset}` (OTP reset via the
  CachePort-backed broker, mail optional). New config keys:
  `AUTH_SESSION_TTL/REFRESH`, `AUTH_FINGERPRINT_HEADER`,
  `AUTH_MOBILE_ACCESS_TTL/AUTOVERIFY`, `AUTH_OTP_TTL`; namespaced `auth::` views.
- **SocialAuth: end-to-end social sign-in.** `GET /auth/social/{driver}` →
  provider redirect, `/callback` maps the profile onto a central user (linked
  identity → email match → create) opening a platform session or returning a
  JWT+refresh pair (`?mode=token`); `POST /auth/social/{driver}/token` verifies
  native-SDK tokens (Google access/id token, Apple identity token vs JWKS) for
  mobile. Links persist in central `social_identities`.
- **Authorization: policy seeding + enforcement surfaces.** `SeedPolicyCommand`
  (CSV policy seed via `config/policy.seed.csv`), HTTP pipeline stages, and
  globally autoloaded `Engine/functions.php` helpers. Auth now requires
  `authorization.policy` and resolves roles through the new `RoleResolver`.
- **Tenancy: `var/tenants.json` default tenant for the CLI.** `tenant:create`
  records the provisioned tenant (last created = default) so `tenant:delete` /
  `tenant:host:add` work without `--tenant`/`--slug`; new `tenant:remember`
  backfills pre-existing tenants (`--slug`, `--tenant`, `--all`, or interactive).
  Hints are re-validated against the registry and stale entries self-drop.
- **`hkm plugins update` — full analyse + sync.** Update now compares every
  publishable surface (config, database migrations/tenant-template/seeders/
  factories, resources, ui) byte-for-byte against the project: publishes NEW
  files, refreshes content-drifted files (plugin wins), re-syncs a drifted
  plugin ui mirror (+ glue regen), and runs migrations when a central OR tenant
  migration changed. Dry-run previews the full analysis.
- **Kernel: request-scoped `client.ip` binding.** `OnDemandLoader::load()`
  exposes the client IP in the request container so request-scoped services
  (e.g. the audit trail) can attribute an action's origin without threading it
  through controllers.

### Changed
- **Tenant-membership is now part of the user fetch.** `UserServiceContract`
  id-based operations take a `checkMembership` flag; `ModelUserProvider` fetches
  with membership enforced, so on a tenant-scoped request a user without an
  active seat is indistinguishable from a non-existent user.
- **Tenant-scoped tables moved to `database/tenant-template/`.** Auth
  (personal access tokens, refresh tokens, auth_sessions), Authorization
  (casbin_rule) and OAuth2 (oauth_* tables) migrations are now provisioned per
  tenant database instead of the central DB.
- **User outbox refactored into GDA layers** (`OutboxRelayService` +
  `OutboxRepository` replace the Infrastructure outbox writer/relay pair) and
  the email-verification flow gained a full page path (`VerifyEmailResult`,
  `account/verify` view, `VerifyEmail.tsx` site page).
- **`hkm` tenant migrate passes are now independent.** A plugin shipping only
  tenant-template migrations still gets its tenant pass, and `tenant:migrate`
  is triggered by shipped tenant-template files (registry-driven) instead of a
  `tenants` key in `config/let-migrate.php`.
- `modules/let-migrate` bumped: safe transaction handling around implicit DDL
  commits; unsigned integers, CHECK constraints and table options in the schema
  builder.

### Fixed
- **`AuthUserProxy::withSecurity()`/`withAccessToken()` dropped `joinedAt`**,
  shifting constructor arguments and throwing a `TypeError` on every session /
  JWT guard resolution.

## [1.0.8] - 2026-07-11

### Fixed
- **`tenant:migrate` command collision.** The kernel's generic LetMigrate
  `tenant:*` commands (registered via the `Commands` plugin's migration factory)
  were overwriting the Tenancy plugin's registry-based `tenant:migrate` under the
  CLI's last-wins registration, so the wrong command ran and demanded a
  `tenants` resolver config the project does not use. The generic factory now
  yields to any command a plugin already claimed via the new
  `CliPipeline::hasQueued()` — so the Tenancy command wins when Tenancy is
  enabled, and the kernel commands still register normally when it is not.

### Changed
- **Tenancy `tenant:migrate` template path is now project-relative.** The default
  template migrations path resolves under the active project root
  (`projects/<name>/database/tenant-template`) via `Paths::project()`. The
  `TENANCY_TEMPLATE_PATH` override is honoured as-is when absolute, or resolved
  under the project root when relative. The previous plugin-directory fallback
  was removed.

> Tenant migrations against MySQL / SQL Server also required a companion fix in
> the `let-migrate` module (DDL implicitly commits, closing the open
> transaction) — released separately in that package.

## [1.0.7] - 2026-07-11

### Added
- **`hkm plugins upgrade [project]` — split-safe project upgrade.** A new
  command (aliases: `reconcile`, `migrate`) that upgrades a project after the
  plugins it depends on have changed, in three idempotent phases: (1) dependency
  healing — auto-enable the provider of any domain a plugin newly `requires`;
  (2) assets + migrations — publish each enabled plugin's NEW assets and run its
  pending migrations (delegates to `update`; already-applied migrations skip by
  name); (3) **split reconciliation** — when a plugin SPLITS and a migration file
  moves to a new plugin (e.g. Feedback extracted from User), the migration's
  ownership in `var/plugin-assets.json` transfers to the new owner WITHOUT
  touching the database. The shared `let_migrations` row is keyed by filename and
  stays applied, so the table AND its data are preserved — and a later `disable`
  of the OLD plugin can no longer roll back (drop) a table the NEW plugin owns.

### Fixed
- Plugin asset publishing now includes `database/tenant-template` migrations
  (previously never copied into projects), so tenant-scoped tables ship on
  enable/update and tenant-template splits reconcile correctly.

## [1.0.6] - 2026-07-09

### Added
- **Project route policy — disable plugin routes without forking.** A plugin
  still owns and declares its routes, but the deploying project is now the
  final authority: `proj.json` gains `"routePolicy": { "disable": [...] }`
  (wired via the new `Kernel::withRoutePolicy()` +
  `EntryHelpers::projectRoutePolicy()`). Each spec is either `"METHOD /path"`
  (one plugin route) or a module domain like `"oauth.server"` (every route that
  module solves). Applied at boot to plugin routes BEFORE project routes
  compile, so a project can veto a plugin route and re-declare its own on the
  freed key. A spec matching nothing fails the build with a descriptive error —
  typos never pass silently.
- **`hkm <command> --dev`** — pin a single invocation to the DEVELOPMENT kernel
  instead of the installed stable copy. Resolves via the new `HKM_DEV_HOME`
  config key (set once with `hkm-config set-dev-home <checkout>`, validated),
  or by walking up from a repo-built launcher to the nearest `composer.json`.
  Exports `HKM_KERNEL_HOME` + `HKM_CLI_PATH` for the child process only —
  nothing persistent changes, and the flag is stripped before downstream arg
  parsing. Fails loudly when no dev kernel is found (never silently falls back
  to stable).
- `hkm-config set-dev-home <path>` subcommand + `HKM_DEV_HOME` in `hkm help`;
  contributor "Dev environment" guide in `tools/README.md`.
- New-project templates updated: scaffolded `proj.json` ships a
  `routePolicy.disable` stub, the bootstrap wires `withRoutePolicy(...)`, and
  the project README documents the three route verbs (add / override / disable).

## [1.0.5] - 2026-07-08

### Added
- New projects also ship a full Apache virtual-host sample
  (`app/apache.conf.example`) alongside the nginx one — DocumentRoot pinned to
  `app/public`, dotfiles denied, only `index.php` executable, security headers.

## [1.0.4] - 2026-07-08

### Security
- Scaffolded `.env` (which holds the generated `APP_KEY`) is now written
  `chmod 600` (owner-only); `~/.config/hkm/config.env` too.
- Debug output is force-disabled when `APP_ENV=production`, even if `APP_DEBUG`
  was left `true` in a mis-set `.env` — production never leaks internals.
- New projects ship an `app/public/.htaccess` (Apache) and an
  `app/nginx.conf.example` (nginx): deny dotfiles (`.env`, `.git`), disable
  directory listing, drop `X-Powered-By`, add baseline security headers, and
  route through the single front controller with docroot pinned to `app/public`.

### Added
- `HKM_USERDATA_DIR` — relocate the persistent registry (`projects.json` +
  `platform.json`) outside the kernel install so a kernel update never
  overwrites it. Honoured by the `hkm` CLI (registry) and the PHP
  `DomainResolver`; falls back to `<kernel>/projects` when unset.
- The `.deb` marks `projects.json` + `platform.json` as dpkg conffiles, so an
  in-place upgrade preserves a user's registrations even without relocating.

### Changed
- `hkm-config` now sets up the FULL required environment in one run: it
  resolves + pins `HKM_KERNEL_HOME`, and creates a persistent userdata dir
  (`XDG_DATA_HOME/hkm` or `~/.local/share/hkm`), migrates any existing
  registry into it, and pins `HKM_USERDATA_DIR`.

## [1.0.3] - 2026-07-08

### Changed
- Scaffolding templates moved from `tools/src/templates/` to a top-level
  `templates/` directory so they ship inside the kernel payload. `tools/` is not
  bundled, which previously broke `hkm new` / `hkm ui init` on packaged installs.

### Fixed
- `hkm run` / `hkm run --pick` / the registry now **self-locate the installed
  kernel** (`/opt/hkm-kernel`, or the dir relative to the launcher) instead of
  only using env vars or a dev tree found by walking up from the CWD. Fixes
  "Kernel registry not found" on packaged installs and stops an installed
  launcher from silently using a development kernel.
- `hkm-config` is now a real config checker: it resolves the kernel, verifies
  `vendor/autoload.php` + the projects registry, and writes/repairs
  `HKM_KERNEL_HOME` in `~/.config/hkm/config.env`.
- The launcher now **loads `~/.config/hkm/config.env`** at startup (real
  environment variables still win), so `hkm-config` settings actually apply.

## [1.0.2] - 2026-07-07

### Changed
- `hkm upgrade` now performs the update automatically for packaged installs:
  it detects the OS, downloads the matching release artifact (`.deb` / `.tar.gz`
  / `.zip`), and installs it (Linux: `apt`; macOS: extract + `install.sh`;
  Windows: downloads and points at `install.bat`). Previously it only printed
  manual instructions.

## [1.0.1] - 2026-07-07

### Changed
- The Sentinel ASCII banner + version now shows as the header of `hkm` and
  `hkm help` (previously only on `hkm version`).

## [1.0.0] - 2026-07-07

First native release — the framework ships as OS-native bundles for Linux,
macOS, and Windows, built and published automatically from a `v*` tag.

### Added
- **Native `hkm` launcher** (Zig) for Linux, macOS (universal arm64 + x86_64),
  and Windows, cross-compiled from a single Linux host.
- **`hkm doctor`** — verifies PHP ≥ 8.4.1, required extensions
  (json, mbstring, ctype, tokenizer, filter, pdo, openssl, curl, fileinfo), a
  PDO driver, and reports the resolved kernel path.
- **`hkm version` / `--version` / `-v`** with a Sentinel ASCII banner.
- **`hkm upgrade [--check]`** — checks the repo's `v*` tags for a newer release
  and updates a git-checkout install (packaged installs get reinstall guidance).
- **Self-locating kernel** — the launcher finds the kernel relative to its own
  executable, so `.app`/zip/portable installs need no environment variable.
- **`tools/bundle.sh`** — assembles the `.deb`, macOS `.app` tarball, and Windows
  `.zip`; ships source (`src`, `plugins`, `projects`, `modules`) and resolves
  Composer dependencies on the target at install time (`vendor/` not bundled).
  `MODULES=git` mode fetches path-repo modules from pinned commits instead.
- **CI** (`.github/workflows/ci.yml`) — PHPUnit + Zig cross-builds on push/PR to `main`.
- **Release** (`.github/workflows/release.yml`) — test-gated; builds all three
  OS bundles on Linux and publishes the GitHub release automatically.
- **Self-hosted Zig toolchain** fetch (`tools/ci/setup-zig.sh`) so CI is immune
  to upstream purging the pinned dev build.
- **Kernel unit test suite** (`tests/Unit/Kernel/`) — Identity, SecurityVerdict,
  FrameworkException/ValidationException, DependencyGraphCalculator, Request,
  Response (427 tests total, all green).

### Changed
- **Minimum PHP is now 8.4.1** (aligned with the actual Symfony 8 dependency);
  previously advertised as 8.2+.
- The kernel is packaged under `/opt/hkm-kernel` with `hkm` on `PATH`.

### Fixed
- PSR-4 autoloading violations: split `SeedCommands.php` into one class per file
  and excluded path-loaded `database/{seeders,migrations,factories}` from the
  classmap.
- Registered the Cookie and Pageflow support helpers in Composer's `files`
  autoload so their global functions resolve.
- Added a tracked `phpunit.xml.dist` so CI finds the test configuration
  (`phpunit.xml` is gitignored).
- Windows cross-compilation: guarded POSIX-only raw-mode TTY code.

[Unreleased]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.7...HEAD
[1.0.7]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.6...v1.0.7
[1.0.6]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.5...v1.0.6
[1.0.5]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.4...v1.0.5
[1.0.4]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.3...v1.0.4
[1.0.3]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.2...v1.0.3
[1.0.2]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/AlfaCode-Team/php-service-platform/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/AlfaCode-Team/php-service-platform/releases/tag/v1.0.0
